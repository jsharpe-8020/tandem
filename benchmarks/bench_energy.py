#!/usr/bin/env python3
"""Whole-tree macOS energy and real memory benchmark for Tandem.

Inspired by Pond's bench/energy_sample.py. Recursively walks descendant PIDs
(e.g., --osa-worker, --grip-helper, helper Chrome processes) and samples:
  - ps TIME (CPU seconds) & RSS
  - top POWER (Energy Impact), IDLEW (idle wakeups), and MEM (includes Metal/GPU memory)

Zero root privileges and zero third-party dependencies required.
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


def child_tree(roots: list[int]) -> list[int]:
    found: set[int] = set()
    todo = list(roots)
    while todo:
        pid = todo.pop()
        if pid in found or pid <= 1:
            continue
        found.add(pid)
        res = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True)
        for tok in res.stdout.split():
            if tok.isdigit():
                todo.append(int(tok))
    return sorted(found)


def parse_cpu_seconds(raw: str) -> float:
    days = 0
    s = raw.strip()
    if "-" in s:
        d, s = s.split("-", 1)
        days = int(d)
    parts = [float(x) for x in s.split(":")]
    secs = 0.0
    for p in parts:
        secs = secs * 60.0 + p
    return days * 86_400.0 + secs


def parse_top_mem_mb(raw: str) -> float:
    s = raw.strip().rstrip("+-")
    if not s:
        return 0.0
    unit = s[-1].upper()
    if unit in ("K", "M", "G", "T"):
        num = float(s[:-1] or 0.0)
        mult = {"K": 1.0 / 1024.0, "M": 1.0, "G": 1024.0, "T": 1024.0 * 1024.0}[unit]
        return num * mult
    if unit == "B":
        return float(s[:-1] or 0.0) / (1024.0 * 1024.0)
    return float(s) / (1024.0 * 1024.0)


def sample_once(roots: list[int]) -> dict[str, Any] | None:
    pids = child_tree(roots)
    if not pids:
        return None
    arg = ",".join(str(p) for p in pids)
    ps_res = subprocess.run(["ps", "-o", "pid=,time=,rss=,comm=", "-p", arg], capture_output=True, text=True)
    if not ps_res.stdout.strip():
        return None

    procs: dict[str, dict[str, Any]] = {}
    for line in ps_res.stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        pid_s, tm_s, rss_s, comm = parts
        try:
            procs[pid_s] = {
                "cpu_s": parse_cpu_seconds(tm_s),
                "rss_mb": round(int(rss_s) / 1024.0, 2),
                "comm": comm.rsplit("/", 1)[-1],
                "power": 0.0,
                "idlew": 0,
                "top_mb": round(int(rss_s) / 1024.0, 2),
            }
        except ValueError:
            continue

    if not procs:
        return None

    cmd = ["top", "-l", "2", "-s", "1", "-stats", "pid,power,idlew,mem"]
    for p in pids:
        cmd.extend(["-pid", str(p)])
    top_res = subprocess.run(cmd, capture_output=True, text=True)
    tail = top_res.stdout.split("PID")[-1].splitlines()[1:] if "PID" in top_res.stdout else []
    for line in tail:
        cols = line.split()
        if len(cols) >= 3 and cols[0] in procs:
            try:
                procs[cols[0]]["power"] = float(cols[1])
            except ValueError:
                pass
            try:
                procs[cols[0]]["idlew"] = int(cols[2].rstrip("+"))
            except ValueError:
                pass
            if len(cols) >= 4:
                try:
                    procs[cols[0]]["top_mb"] = round(parse_top_mem_mb(cols[3]), 2)
                except ValueError:
                    pass

    return {"t": time.time(), "pids": pids, "procs": procs}


def summarize(samples: list[dict[str, Any]]) -> dict[str, Any]:
    if not samples:
        return {"ok": False, "error": "no samples collected"}
    t0, t1 = samples[0]["t"], samples[-1]["t"]
    elapsed = max(0.001, t1 - t0)

    first_cpu: dict[str, float] = {}
    last_cpu: dict[str, float] = {}
    total_powers: list[float] = []
    total_idlews: list[int] = []
    peak_top_mb = 0.0
    peak_rss_mb = 0.0
    comms: set[str] = set()

    for s in samples:
        p_sum = 0.0
        i_sum = 0
        tmb_sum = 0.0
        rmb_sum = 0.0
        for pid_s, info in s["procs"].items():
            if pid_s not in first_cpu:
                first_cpu[pid_s] = info["cpu_s"]
            last_cpu[pid_s] = info["cpu_s"]
            p_sum += float(info.get("power", 0.0))
            i_sum += int(info.get("idlew", 0))
            tmb_sum += float(info.get("top_mb", 0.0))
            rmb_sum += float(info.get("rss_mb", 0.0))
            comms.add(str(info.get("comm", "")))
        total_powers.append(p_sum)
        total_idlews.append(i_sum)
        peak_top_mb = max(peak_top_mb, tmb_sum)
        peak_rss_mb = max(peak_rss_mb, rmb_sum)

    cpu_delta = sum(max(0.0, last_cpu[k] - first_cpu[k]) for k in last_cpu)
    # Single-sample fallback: report elapsed wall as sample window of ~1s.
    eff_elapsed = elapsed if len(samples) >= 2 else 1.0
    cpu_per_hour = cpu_delta * (3600.0 / eff_elapsed)
    mean_power = sum(total_powers) / len(total_powers)
    mean_idlew = sum(total_idlews) / len(total_idlews)

    return {
        "ok": True,
        "samples": len(samples),
        "elapsed_s": round(elapsed, 2),
        "cpu_s": round(cpu_delta, 3),
        "cpu_s_per_hour": round(cpu_per_hour, 1),
        "mean_energy_impact": round(mean_power, 3),
        "mean_idle_wakeups": round(mean_idlew, 1),
        "peak_top_mb": round(peak_top_mb, 2),
        "peak_rss_mb": round(peak_rss_mb, 2),
        "process_names": sorted(c for c in comms if c),
    }


def ping_daemon_control(sock_path: str, timeout_s: float = 2.0) -> dict[str, Any] | None:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if os.path.exists(sock_path):
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.settimeout(1.0)
                s.connect(sock_path)
                s.sendall(b'{"tandem_control":"status"}\n')
                data = b""
                while b"\n" not in data and len(data) < 65536:
                    chunk = s.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                s.close()
                line = data.split(b"\n", 1)[0]
                return json.loads(line.decode("utf-8"))
            except OSError:
                time.sleep(0.05)
        else:
            time.sleep(0.05)
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description="Whole-tree energy & real memory benchmark for Tandem")
    ap.add_argument("--daemon-idle", action="store_true", help="Launch a temporary tandem --daemon and measure idle footprint")
    ap.add_argument("--binary", type=str, default=str(Path(__file__).resolve().parent.parent / ".build/release/tandem"))
    ap.add_argument("--pids", type=int, nargs="*", default=[], help="Monitor existing PIDs instead of launching daemon")
    ap.add_argument("--seconds", type=float, default=10.0, help="Measurement duration in seconds")
    ap.add_argument("--interval", type=float, default=2.0, help="Seconds between sample starts")
    ap.add_argument("--out", type=str, default=None, help="Optional JSONL path to write raw samples")
    ap.add_argument("--json", action="store_true", help="Print JSON summary only")
    args = ap.parse_args()

    proc: subprocess.Popen[bytes] | None = None
    tmp_dir: tempfile.TemporaryDirectory[str] | None = None
    roots = list(args.pids)

    try:
        if args.daemon_idle or not roots:
            if not os.path.exists(args.binary):
                print(f"Binary not found: {args.binary} (run `make build` first)", file=sys.stderr)
                return 2
            tmp_dir = tempfile.TemporaryDirectory(prefix="tdm-en-")
            sock_path = os.path.join(os.path.realpath(tmp_dir.name), "d.sock")
            proc = subprocess.Popen(
                [args.binary, "--daemon", "--socket", sock_path],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            roots = [proc.pid]
            ping = ping_daemon_control(sock_path, timeout_s=3.0)
            if not ping or not ping.get("ok"):
                print("Daemon control ping failed during energy benchmark.", file=sys.stderr)
                return 1
            time.sleep(0.25)

        samples: list[dict[str, Any]] = []
        end = time.time() + max(0.5, args.seconds)
        out_fh = open(args.out, "a", encoding="utf-8") if args.out else None
        try:
            while True:
                t0 = time.time()
                s = sample_once(roots)
                if s is not None:
                    samples.append(s)
                    if out_fh is not None:
                        out_fh.write(json.dumps(s) + "\n")
                        out_fh.flush()
                else:
                    break
                if time.time() >= end:
                    break
                sleep_s = max(0.0, args.interval - (time.time() - t0))
                if sleep_s > 0:
                    time.sleep(sleep_s)
        finally:
            if out_fh is not None:
                out_fh.close()

        summary = summarize(samples)
        if args.json:
            print(json.dumps(summary, indent=2))
        else:
            print(
                "Tandem Energy Benchmark\n"
                f"  samples={summary.get('samples', 0)} elapsed={summary.get('elapsed_s', 0)}s "
                f"procs={','.join(summary.get('process_names', []))}\n"
                f"  cpu={summary.get('cpu_s', 0)}s (~{summary.get('cpu_s_per_hour', 0)}s/hr) "
                f"energy_impact_mean={summary.get('mean_energy_impact', 0)} "
                f"idle_wakeups_mean={summary.get('mean_idle_wakeups', 0)}\n"
                f"  peak_top_mem={summary.get('peak_top_mb', 0)}MB (includes GPU/Metal) "
                f"peak_rss={summary.get('peak_rss_mb', 0)}MB"
            )
        return 0 if summary.get("ok") else 1
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
        if tmp_dir is not None:
            tmp_dir.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())

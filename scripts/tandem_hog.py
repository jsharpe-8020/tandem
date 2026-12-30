#!/usr/bin/env python3
"""Tandem PostHog (tandem_hog.py) — local-first analytics, transcript backfill,
RL digest/playbook generator, and self-contained Warm Paper HTML dashboard.

Zero third-party dependencies (pure Python 3 stdlib).
Privacy: stores normalized hostname-only `domain`, never raw URLs, query strings,
typed text, JS snippets, selectors, or page contents.
"""

from __future__ import annotations

import argparse
import glob
import json
import math
import os
import re
import stat
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

HOME = Path.home()
DATA_DIR = HOME / ".local" / "share" / "tandem"
TELEMETRY_DIR = DATA_DIR / "telemetry"
NATIVE_EVENTS_PATH = Path(
    os.environ.get("TANDEM_TELEMETRY_PATH", str(TELEMETRY_DIR / "events.jsonl"))
).expanduser()
BACKFILL_PATH = TELEMETRY_DIR / "backfill_transcripts.jsonl"
DIGEST_PATH = DATA_DIR / "rl_digest.json"
PLAYBOOK_PATH = DATA_DIR / "rl_playbook.md"
DASHBOARD_PATH = DATA_DIR / "dashboard.html"
BRAIN_GLOB = str(HOME / ".gemini" / "antigravity-cli" / "brain" / "*" / ".system_generated" / "logs" / "transcript.jsonl")

SCHEMA_VERSION = "tandem-event-v1"


def ensure_dirs() -> None:
    for d in (DATA_DIR, TELEMETRY_DIR):
        d.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(d, 0o700)
        except OSError:
            pass


def pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    # Match Swift's Double.rounded() (half-away-from-zero) instead of Python's banker's rounding.
    idx = min(len(s) - 1, max(0, int(math.floor((p / 100.0) * (len(s) - 1) + 0.5))))
    return round(s[idx], 2)


def parse_ts(raw: str | None) -> datetime | None:
    if not raw:
        return None
    try:
        dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except Exception:
        return None


def parse_since_seconds(spec: str | None) -> float | None:
    if not spec:
        return None
    s = spec.strip().lower()
    if len(s) < 2:
        return None
    unit = s[-1]
    try:
        val = float(s[:-1])
    except ValueError:
        return None
    if not math.isfinite(val) or val <= 0:
        return None
    mult = {"s": 1.0, "m": 60.0, "h": 3600.0, "d": 86400.0}.get(unit)
    return val * mult if mult else None


def sanitize_domain(raw_url: str | None) -> str | None:
    if not raw_url or not isinstance(raw_url, str):
        return None
    raw_url = raw_url.strip()
    if not raw_url:
        return None
    try:
        host = (urlparse(raw_url).hostname or "").lower().strip()
        if not host:
            return None
        if host.startswith("www.") and len(host) > 4:
            host = host[4:]
        return host
    except Exception:
        return None


SECRET_PATTERNS = [
    re.compile(r"(?i)(token|api[_-]?key|secret|password|passwd|auth|cookie)=[^\s&\"']+"),
    re.compile(r"(?i)bearer\s+[A-Za-z0-9._\-]+"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{12,}\b"),
    re.compile(r"\bsk-[A-Za-z0-9_\-]{12,}\b"),
]


def redact_secret(raw: str | None) -> str | None:
    if not raw:
        return raw
    out = str(raw)
    for pat in SECRET_PATTERNS:
        out = pat.sub("<REDACTED>", out)
    return out


def safe_write_text(path: Path, content: str, mode: int = 0o600) -> None:
    """Atomically write `content` to `path` with `O_NOFOLLOW` and strict `0o600` mode."""
    if path.is_symlink():
        raise RuntimeError(f"Refusing to overwrite symlink: {path}")
    parent = path.parent
    if parent.is_symlink():
        raise RuntimeError(f"Refusing to write inside symlinked directory: {parent}")
    parent.mkdir(parents=True, exist_ok=True)
    tmp = parent / f".{path.name}.tmp.{os.getpid()}"
    if tmp.is_symlink():
        raise RuntimeError(f"Refusing symlinked temp path: {tmp}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(tmp), flags, mode)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise RuntimeError(f"Refusing non-regular temp file: {tmp}")
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            fh.write(content)
    finally:
        if fd >= 0:
            os.close(fd)
    if path.is_symlink():
        try:
            tmp.unlink()
        except OSError:
            pass
        raise RuntimeError(f"Refusing to replace symlink: {path}")
    os.replace(tmp, path)


def classify_era(ts_str: str, version: str, source: str) -> str:
    if source == "native_telemetry":
        return "v3.4+ (live)"
    m = re.match(r"^(\d+)\.(\d+)", str(version or "").strip())
    if m and (int(m.group(1)), int(m.group(2))) >= (3, 4):
        return "v3.4+ (live)"
    d = (ts_str or "")[:10]
    if d and d <= "2026-12-19":
        return "v2.x (Dec 17-19)"
    if d and d <= "2026-12-26":
        return "v3.0-3.2 (Dec 20-26)"
    return "v3.3 (Dec 27-29)"


def parse_created_completed(content: str) -> float | None:
    m1 = re.search(r"Created At:\s*([0-9T:\-+.Z]+)", content)
    m2 = re.search(r"Completed At:\s*([0-9T:\-+.Z]+)", content)
    if m1 and m2:
        t1, t2 = parse_ts(m1.group(1)), parse_ts(m2.group(1))
        if t1 and t2:
            dt = (t2 - t1).total_seconds() * 1000.0
            if 0 <= dt <= 600_000:
                return round(dt, 2)
    return None


def extract_json_payload(content: str) -> tuple[dict[str, Any] | None, int]:
    lines = [
        l for l in content.splitlines()
        if not l.startswith("Created At:") and not l.startswith("Completed At:")
    ]
    body = "\n".join(lines).strip()
    if not body:
        return None, 0
    idx = body.find("{")
    if idx != -1:
        try:
            obj = json.loads(body[idx:])
            if isinstance(obj, dict):
                return obj, len(body)
        except Exception:
            pass
    return None, len(body)


def sync_transcript_backfill() -> tuple[int, int]:
    """Scan Antigravity transcripts and write sanitized historical events to BACKFILL_PATH."""
    ensure_dirs()
    files = sorted(glob.glob(BRAIN_GLOB))
    events: list[dict[str, Any]] = []
    convos_with_cu = 0

    for fpath in files:
        cid = Path(fpath).parents[2].name
        try:
            raw = Path(fpath).read_text(errors="ignore")
        except OSError:
            continue
        if "computer-use" not in raw and '"cu_' not in raw:
            continue

        steps: list[dict[str, Any]] = []
        for line in raw.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                steps.append(json.loads(line))
            except Exception:
                continue

        convo_events: list[dict[str, Any]] = []
        prev_ta: str | None = None
        prev_failed_ta: str | None = None
        prev_end_dt: datetime | None = None
        consec_same = 0
        seq = 0
        i = 0

        while i < len(steps):
            st = steps[i]
            tcs = st.get("tool_calls") or []
            cu_list: list[tuple[int, str, dict[str, Any]]] = []
            for idx_tc, tc in enumerate(tcs):
                tname = str(tc.get("name", ""))
                args = tc.get("args") or {}
                if tname == "call_mcp_tool":
                    srv = str(args.get("ServerName", "")).strip('"')
                    tn = str(args.get("ToolName", "")).strip('"')
                    if "computer-use" in srv or tn.startswith("cu_"):
                        raw_a = args.get("Arguments", "{}")
                        if isinstance(raw_a, str):
                            try:
                                ca = json.loads(raw_a)
                            except Exception:
                                ca = {}
                        elif isinstance(raw_a, dict):
                            ca = raw_a
                        else:
                            ca = {}
                        if not isinstance(ca, dict):
                            ca = {}
                        cu_list.append((idx_tc, tn, ca))
                elif tname.startswith("cu_"):
                    ca = args if isinstance(args, dict) else {}
                    cu_list.append((idx_tc, tname.split(":")[-1], ca))

            if cu_list:
                res_steps: list[dict[str, Any]] = []
                j = i + 1
                while j < len(steps) and steps[j].get("type") not in ("PLANNER_RESPONSE", "USER_INPUT"):
                    if steps[j].get("type") == "GENERIC":
                        res_steps.append(steps[j])
                    j += 1

                used: set[int] = set()
                for idx_tc, tn, ca in cu_list:
                    rs = None
                    if len(res_steps) == len(tcs) and idx_tc < len(res_steps):
                        rs = res_steps[idx_tc]
                        used.add(idx_tc)
                    else:
                        act = ca.get("action")
                        for ri, r in enumerate(res_steps):
                            if ri in used:
                                continue
                            c = str(r.get("content", ""))
                            if '"ok":' in c or '"timing_ms":' in c or '"error_code":' in c or (act and f'"{act}"' in c):
                                rs = r
                                used.add(ri)
                                break
                    if rs is None:
                        continue

                    content = str(rs.get("content", ""))
                    wall_ms = parse_created_completed(content)
                    payload, body_len = extract_json_payload(content)
                    ts_str = str(rs.get("created_at") or st.get("created_at") or "")
                    cur_dt = parse_ts(ts_str)

                    int_ms: float | None = None
                    ok: bool | None = None
                    err_code: str | None = None
                    backend: str | None = None
                    action = str(ca.get("action") or (ca.get("mode") if tn == "cu_observe" else "") or "").strip().lower()
                    raw_url: str | None = None
                    has_image = "Showing binary file" in content or "image/png" in content

                    if isinstance(payload, dict):
                        if isinstance(payload.get("ok"), bool):
                            ok = payload["ok"]
                        ec = payload.get("error_code")
                        if not ec and isinstance(payload.get("error"), dict):
                            ec = payload["error"].get("code")
                        if ec:
                            err_code = str(ec)
                        tm = payload.get("timing_ms")
                        if isinstance(tm, (int, float)):
                            int_ms = round(float(tm), 2)
                        elif isinstance(tm, dict) and isinstance(tm.get("total"), (int, float)):
                            int_ms = round(float(tm["total"]), 2)
                        if not action and payload.get("action"):
                            action = str(payload["action"]).strip().lower()
                        if isinstance(payload.get("backend"), str):
                            backend = payload["backend"]
                        if isinstance(payload.get("url"), str):
                            raw_url = payload["url"]
                    else:
                        m_ok = re.search(r'"ok"\s*:\s*(true|false)', content)
                        if m_ok:
                            ok = m_ok.group(1) == "true"
                        m_ec = re.search(r'"error_code"\s*:\s*"([^"]+)"', content)
                        if m_ec:
                            err_code = m_ec.group(1)
                        m_tm = re.search(r'"timing_ms"\s*:\s*\{[^}]*"total"\s*:\s*([0-9.]+)', content)
                        if m_tm:
                            int_ms = round(float(m_tm.group(1)), 2)
                        else:
                            m_tm2 = re.search(r'"timing_ms"\s*:\s*([0-9.]+)', content)
                            if m_tm2:
                                int_ms = round(float(m_tm2.group(1)), 2)
                    if not raw_url and isinstance(ca.get("url"), str):
                        raw_url = ca["url"]
                    if ok is None:
                        ok = err_code is None

                    domain = sanitize_domain(raw_url)
                    ta = f"{tn}.{action}" if action else tn
                    seq += 1
                    ms_since_prev: float | None = None
                    if prev_end_dt and cur_dt:
                        gap_ms = (cur_dt - prev_end_dt).total_seconds() * 1000.0
                        if 0 <= gap_ms <= 300_000:
                            ms_since_prev = round(gap_ms, 1)
                    if prev_ta == ta:
                        consec_same += 1
                    else:
                        consec_same = 1
                    retry_of_err = prev_failed_ta is not None and prev_failed_ta == ta

                    props: dict[str, Any] = {
                        "tool": tn,
                        "tool_action": ta,
                        "ok": bool(ok),
                        "timing_ms": int_ms if int_ms is not None else 0.0,
                        "has_internal_timing": int_ms is not None,
                        "wall_ms": wall_ms if wall_ms is not None else 0.0,
                        "queue_wait_ms": 0.0,
                        "response_bytes": body_len,
                        "has_image": has_image,
                        "seq": seq,
                        "batch_size": len(cu_list),
                        "consec_same_action": consec_same,
                        "retry_of_error": retry_of_err,
                    }
                    if action:
                        props["action"] = action
                    if err_code:
                        props["error_code"] = redact_secret(err_code)
                    if backend:
                        props["backend"] = backend
                    if domain:
                        props["domain"] = domain
                    if prev_ta:
                        props["prev_tool_action"] = prev_ta
                    if ms_since_prev is not None:
                        props["ms_since_prev"] = ms_since_prev
                    if isinstance(ca.get("background"), bool):
                        props["background"] = ca["background"]

                    d = ts_str[:10]
                    ver = "2.x" if d and d <= "2026-12-19" else ("3.2" if d and d <= "2026-12-26" else "3.3")
                    convo_events.append({
                        "schema": SCHEMA_VERSION,
                        "event": "tool_call",
                        "source": "transcript_backfill",
                        "ts": ts_str,
                        "version": ver,
                        "session_id": cid[:12],
                        "distinct_id": "antigravity",
                        "properties": props,
                    })
                    prev_ta = ta
                    prev_failed_ta = None if ok else ta
                    if cur_dt:
                        prev_end_dt = cur_dt
            i += 1

        if convo_events:
            convos_with_cu += 1
            events.extend(convo_events)

    safe_write_text(
        BACKFILL_PATH,
        "".join(json.dumps(ev, separators=(",", ":")) + "\n" for ev in events),
        mode=0o600,
    )
    return convos_with_cu, len(events)


def load_events(since_sec: float | None = None) -> list[dict[str, Any]]:
    loaded: list[dict[str, Any]] = []
    seen_native_keys: set[tuple[str, str, str]] = set()
    native_fingerprints: dict[tuple[str, float], list[datetime]] = defaultdict(list)
    now = datetime.now(timezone.utc)

    # Load native telemetry first so it takes precedence over transcript backfill.
    if NATIVE_EVENTS_PATH.is_file() and not NATIVE_EVENTS_PATH.is_symlink():
        for line in NATIVE_EVENTS_PATH.read_text(errors="ignore").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("event") != "tool_call" or not isinstance(ev.get("properties"), dict):
                continue
            ev["source"] = "native_telemetry"
            ts_str = str(ev.get("ts") or "")
            dt = parse_ts(ts_str)
            if since_sec is not None:
                if not dt or (now - dt).total_seconds() > since_sec:
                    continue
            sid = str(ev.get("session_id") or "")
            ta = str(ev["properties"].get("tool_action") or "")
            tm = round(float(ev["properties"].get("timing_ms") or 0.0), 1)
            if ev["properties"].get("error_code"):
                ev["properties"]["error_code"] = redact_secret(ev["properties"]["error_code"])
            seen_native_keys.add((sid, ts_str[:19], ta))
            if dt and tm > 0:
                native_fingerprints[(ta, tm)].append(dt)
            loaded.append(ev)

    if BACKFILL_PATH.is_file() and not BACKFILL_PATH.is_symlink():
        for line in BACKFILL_PATH.read_text(errors="ignore").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("event") != "tool_call" or not isinstance(ev.get("properties"), dict):
                continue
            ev["source"] = "transcript_backfill"
            ts_str = str(ev.get("ts") or "")
            dt = parse_ts(ts_str)
            if since_sec is not None:
                if not dt or (now - dt).total_seconds() > since_sec:
                    continue
            sid = str(ev.get("session_id") or "")
            ta = str(ev["properties"].get("tool_action") or "")
            tm = round(float(ev["properties"].get("timing_ms") or 0.0), 1)
            if (sid, ts_str[:19], ta) in seen_native_keys:
                continue
            if dt and tm > 0:
                win = (tm / 1000.0) + 10.0
                if any(abs((ndt - dt).total_seconds()) <= win for ndt in native_fingerprints.get((ta, tm), ())):
                    continue
            if ev["properties"].get("error_code"):
                ev["properties"]["error_code"] = redact_secret(ev["properties"]["error_code"])
            loaded.append(ev)

    loaded.sort(key=lambda e: str(e.get("ts") or ""))
    return loaded


def compute_net_savings(
    events: list[dict[str, Any]],
    now: datetime | None = None,
    nested_flags: list[bool] | None = None,
) -> dict[str, Any]:
    """Conservative net-savings accounting mirroring TelemetryStore.computeNetSavings()."""
    if now is None:
        now = datetime.now(timezone.utc)
    max_call_ms = 120_000.0
    obs_share, obs_tok, obs_sec = 0.50, 1200.0, 2.2
    batch_share, batch_tok, batch_sec = 0.60, 350.0, 5.0
    direct_ae_sec = 0.20
    chars_per_token = 4.0

    model = {
        "max_call_ms": max_call_ms,
        "chars_per_token": chars_per_token,
        "obs_ax_credit_share": obs_share,
        "obs_ax_tokens": obs_tok,
        "obs_ax_seconds": obs_sec,
        "batch_credit_share": batch_share,
        "batch_tokens": batch_tok,
        "batch_seconds": batch_sec,
        "direct_ae_seconds": direct_ae_sec,
    }
    parsed: list[tuple[datetime, dict[str, Any], bool]] = []
    for i, ev in enumerate(events):
        dt = parse_ts(str(ev.get("ts") or ""))
        if dt is not None:
            is_nested = bool(nested_flags[i]) if nested_flags is not None and i < len(nested_flags) else bool(ev["properties"].get("in_script"))
            parsed.append((dt, ev, is_nested))

    out: dict[str, Any] = {"model": model}
    now_ts = now.timestamp()
    for name, secs in (("day", 86_400.0), ("week", 7 * 86_400.0), ("month", 30 * 86_400.0)):
        cutoff_ts = now_ts - secs
        calls = 0
        tok_saved = 0.0
        tok_spent = 0.0
        sec_saved = 0.0
        sec_spent = 0.0
        for dt, ev, is_nested in parsed:
            t = dt.timestamp()
            if t < cutoff_ts or t > now_ts:
                continue
            p = ev["properties"]
            ta = str(p.get("tool_action") or p.get("tool") or "unknown")
            ok = bool(p.get("ok", True))
            t_ms = max(0.0, float(p.get("timing_ms") or 0.0))
            rbytes = max(0, int(p.get("response_bytes") or 0))
            backend = p.get("backend")
            if is_nested:
                if ok:
                    tok_saved += batch_share * batch_tok
                    sec_saved += batch_share * batch_sec
                continue
            calls += 1
            tok_spent += rbytes / chars_per_token
            sec_spent += min(t_ms, max_call_ms) / 1000.0
            if ok:
                if (
                    ta == "cu_observe"
                    or ta.startswith("cu_observe.ax")
                    or ta in ("cu_observe.search", "cu_observe.expand_ref", "cu_observe.inspect_ref", "cu_observe.read_text_ref")
                ):
                    tok_saved += obs_share * obs_tok
                    sec_saved += obs_share * obs_sec
                if ta in ("cu_chrome.fill_fields", "cu_run"):
                    tok_saved += batch_share * batch_tok
                    sec_saved += batch_share * batch_sec
                if backend == "direct_ae":
                    sec_saved += direct_ae_sec
        ts_i = int(math.floor(tok_saved + 0.5))
        tp_i = int(math.floor(tok_spent + 0.5))
        def _r1(x: float) -> float:
            return math.copysign(math.floor(abs(x) * 10.0 + 0.5) / 10.0, x)
        ss_r = _r1(sec_saved)
        sp_r = _r1(sec_spent)
        out[name] = {
            "calls": calls,
            "tokens_saved": ts_i,
            "tokens_spent": tp_i,
            "net_tokens": ts_i - tp_i,
            "seconds_saved": ss_r,
            "seconds_spent": sp_r,
            "net_seconds": _r1(ss_r - sp_r),
        }
    return out


def analyze_events(events: list[dict[str, Any]]) -> dict[str, Any]:
    # Pre-pass: flag nested cu_script inner calls (explicit in_script=true or legacy timestamp overlap)
    # so top-level totals, eval streaks, n-grams, and LLM think-time are never double-counted.
    by_sid_idx: dict[str, list[int]] = defaultdict(list)
    nested_flags: list[bool] = [False] * len(events)
    parsed_dts: list[datetime | None] = [parse_ts(str(e.get("ts") or "")) for e in events]
    for i, ev in enumerate(events):
        p = ev["properties"]
        if p.get("in_script"):
            nested_flags[i] = True
        by_sid_idx[str(ev.get("session_id") or "unknown")].append(i)

    for _, idxs in by_sid_idx.items():
        idxs_sorted = sorted(idxs, key=lambda idx: (parsed_dts[idx] or datetime.min.replace(tzinfo=timezone.utc), int(events[idx]["properties"].get("seq") or 0)))
        for pos, script_idx in enumerate(idxs_sorted):
            se = events[script_idx]
            sp = se["properties"]
            if se.get("source") != "native_telemetry":
                continue
            ta = str(sp.get("tool_action") or sp.get("tool") or "")
            t_end = parsed_dts[script_idx]
            if ta != "cu_script" or t_end is None:
                continue
            s_ms = float(sp.get("timing_ms") or 0.0)
            back = pos - 1
            while back >= 0:
                j = idxs_sorted[back]
                je = events[j]
                jp = je["properties"]
                if je.get("source") != "native_telemetry":
                    break
                if jp.get("gap_is_idle"):
                    if jp.get("in_script"):
                        back -= 1
                        continue
                    break
                t_j = parsed_dts[j]
                if t_j is None:
                    break
                dt_ms = (t_end - t_j).total_seconds() * 1000.0
                if 0.0 <= dt_ms <= s_ms + 50.0:
                    nested_flags[j] = True
                    back -= 1
                else:
                    break

    total_calls = 0
    native_calls = 0
    backfill_calls = 0
    nested_script_calls = 0
    err_calls = 0

    def _new_src_bucket() -> dict[str, Any]:
        return {"count": 0, "err_count": 0, "timings": [], "walls": [], "queues": [], "bytes": []}

    sessions_map: dict[str, list[tuple[dict[str, Any], bool]]] = defaultdict(list)
    by_action: dict[str, dict[str, Any]] = defaultdict(lambda: {
        "count": 0, "err_count": 0, "timings": [], "walls": [], "queues": [],
        "bytes": [], "backends": Counter(), "error_codes": Counter(), "sources": Counter(),
        "domains": Counter(), "era_timings": defaultdict(list),
        "by_source": defaultdict(_new_src_bucket),
    })
    by_era: dict[str, dict[str, Any]] = defaultdict(lambda: {
        "calls": 0, "errs": 0, "timings": [], "walls": [], "eval_timings": [], "nav_timings": [],
        "new_tab_timings": [], "type_index_timings": [], "click_index_timings": [],
    })
    ngrams: Counter[str] = Counter()
    err_funnel: Counter[tuple[str, str]] = Counter()
    domains_cnt: Counter[str] = Counter()
    by_client: dict[str, dict[str, Any]] = defaultdict(lambda: {
        "calls": 0, "err_count": 0, "timings": [], "eval_runs": defaultdict(int), "eval_streak_calls": 0
    })
    retry_attempts = 0
    retry_successes = 0
    osa_fallbacks = 0
    total_exec_ms = 0.0
    total_queue_ms = 0.0
    total_wall_ms = 0.0
    total_think_ms = 0.0
    streak_dist: Counter[int] = Counter()
    max_eval_streak = 0
    eval_streak_calls = 0
    all_int_timings: list[float] = []

    for i, ev in enumerate(events):
        is_nested = nested_flags[i]
        props = ev["properties"]
        src = str(ev.get("source") or "native_telemetry")
        ver = str(ev.get("version") or "")
        ts = str(ev.get("ts") or "")
        sid = str(ev.get("session_id") or "unknown")
        era = classify_era(ts, ver, src)
        ta = str(props.get("tool_action") or props.get("tool") or "unknown")
        ok = bool(props.get("ok", True))
        has_int = bool(props.get("has_internal_timing", src == "native_telemetry"))
        t_ms = float(props.get("timing_ms") or 0.0)
        q_ms = float(props.get("queue_wait_ms") or 0.0)
        w_ms = float(props.get("wall_ms") or (t_ms if src == "native_telemetry" else 0.0))
        rbytes = int(props.get("response_bytes") or 0)
        ec = props.get("error_code")
        backend = props.get("backend")
        domain = props.get("domain")
        prev_ta = props.get("prev_tool_action")
        ms_gap = props.get("ms_since_prev")
        gap_is_idle = bool(props.get("gap_is_idle"))

        sessions_map[sid].append((ev, is_nested))

        # Per-action stats include all calls (including nested cu_script inner calls).
        a = by_action[ta]
        sb = a["by_source"][src]
        a["count"] += 1
        sb["count"] += 1
        if not ok:
            a["err_count"] += 1
            sb["err_count"] += 1
            err_funnel[(ta, str(ec or "UNKNOWN"))] += 1
        if has_int and (t_ms > 0 or src == "native_telemetry"):
            a["timings"].append(t_ms)
            sb["timings"].append(t_ms)
            if not is_nested:
                all_int_timings.append(t_ms)
                total_exec_ms += t_ms
        if w_ms > 0:
            a["walls"].append(w_ms)
            sb["walls"].append(w_ms)
            if not is_nested:
                total_wall_ms += w_ms
        if src == "native_telemetry":
            a["queues"].append(q_ms)
            sb["queues"].append(q_ms)
            if not is_nested:
                total_queue_ms += q_ms
        a["bytes"].append(rbytes)
        sb["bytes"].append(rbytes)
        if backend:
            a["backends"][str(backend)] += 1
            if str(backend) == "osascript":
                osa_fallbacks += 1
        if ec:
            a["error_codes"][str(ec)] += 1
        a["sources"][src] += 1
        if domain:
            a["domains"][str(domain)] += 1
            domains_cnt[str(domain)] += 1
        if has_int and (t_ms > 0 or src == "native_telemetry"):
            a["era_timings"][era].append(t_ms)

        if is_nested:
            nested_script_calls += 1
            continue

        total_calls += 1
        if src == "native_telemetry":
            native_calls += 1
        else:
            backfill_calls += 1
        if not ok:
            err_calls += 1

        er = by_era[era]
        er["calls"] += 1
        if not ok:
            er["errs"] += 1
        if has_int and (t_ms > 0 or src == "native_telemetry"):
            er["timings"].append(t_ms)
            if ta == "cu_chrome.eval":
                er["eval_timings"].append(t_ms)
            elif ta == "cu_chrome.navigate":
                er["nav_timings"].append(t_ms)
            elif ta == "cu_chrome.new_tab":
                er["new_tab_timings"].append(t_ms)
            elif ta == "cu_chrome.type_index":
                er["type_index_timings"].append(t_ms)
            elif ta == "cu_chrome.click_index":
                er["click_index_timings"].append(t_ms)
        if w_ms > 0:
            er["walls"].append(w_ms)

        if prev_ta:
            ngrams[f"{prev_ta} -> {ta}"] += 1
        if props.get("retry_of_error"):
            retry_attempts += 1
            if ok:
                retry_successes += 1
        if isinstance(ms_gap, (int, float)) and 0 <= ms_gap <= 120_000:
            idle_gap = float(ms_gap) if (gap_is_idle or src != "native_telemetry") else max(0.0, float(ms_gap) - t_ms)
            total_think_ms += idle_gap

        cid = str(ev.get("distinct_id") or "").strip() or "local"
        cb = by_client[cid]
        cb["calls"] += 1
        if not ok:
            cb["err_count"] += 1
        if has_int and (t_ms > 0 or src == "native_telemetry"):
            cb["timings"].append(t_ms)
        if ta == "cu_chrome.eval":
            cb["eval_runs"][sid] += 1
        else:
            crun = cb["eval_runs"][sid]
            if crun >= 3:
                cb["eval_streak_calls"] += crun
            cb["eval_runs"][sid] = 0

    # Eval streak distribution per session (top-level calls only)
    session_summaries: list[dict[str, Any]] = []
    for sid, evs in sessions_map.items():
        evs_sorted = sorted(evs, key=lambda pair: (int(pair[0]["properties"].get("seq") or 0), str(pair[0].get("ts") or "")))
        run = 0
        s_max = 0
        s_errs = 0
        s_calls = 0
        s_exec = 0.0
        s_queue = 0.0
        s_wall = 0.0
        s_domains: Counter[str] = Counter()
        s_sources: set[str] = set()
        replay_steps: list[dict[str, Any]] = []
        for e, is_nested in evs_sorted:
            p = e["properties"]
            src = str(e.get("source") or "native_telemetry")
            ta = str(p.get("tool_action") or p.get("tool") or "")
            ok = bool(p.get("ok", True))
            t_ms = float(p.get("timing_ms") or 0.0)
            q_ms = float(p.get("queue_wait_ms") or 0.0)
            w_ms = float(p.get("wall_ms") or (t_ms if src == "native_telemetry" else 0.0))
            raw_gap = float(p.get("ms_since_prev") or 0.0)
            gap_ms = raw_gap if (p.get("gap_is_idle") or src != "native_telemetry") else max(0.0, raw_gap - t_ms)
            s_sources.add(src)
            if p.get("domain"):
                s_domains[str(p["domain"])] += 1
            if not is_nested:
                s_calls += 1
                if not ok:
                    s_errs += 1
                s_exec += t_ms
                s_queue += q_ms
                s_wall += w_ms
                if ta == "cu_chrome.eval":
                    run += 1
                    if run > s_max:
                        s_max = run
                else:
                    if run >= 3:
                        streak_dist[run] += 1
                        eval_streak_calls += run
                    run = 0
            if len(replay_steps) < 120:
                replay_steps.append({
                    "seq": int(p.get("seq") or len(replay_steps) + 1),
                    "ts": str(e.get("ts") or "")[11:19],
                    "ta": ta,
                    "ok": ok,
                    "ec": p.get("error_code") or "",
                    "t_ms": round(t_ms, 1),
                    "q_ms": round(q_ms, 1),
                    "w_ms": round(w_ms, 1),
                    "gap_ms": round(gap_ms, 1),
                    "domain": p.get("domain") or "",
                    "backend": p.get("backend") or "",
                    "bytes": int(p.get("response_bytes") or 0),
                    "in_script": is_nested,
                })
        if run >= 3:
            streak_dist[run] += 1
            eval_streak_calls += run
        if s_max > max_eval_streak:
            max_eval_streak = s_max

        session_summaries.append({
            "session_id": sid,
            "source": "native_telemetry" if "native_telemetry" in s_sources else "transcript_backfill",
            "version": str(evs_sorted[-1][0].get("version") or ""),
            "started_at": str(evs_sorted[0][0].get("ts") or "")[:19].replace("T", " "),
            "calls": s_calls,
            "errors": s_errs,
            "exec_s": round(s_exec / 1000.0, 2),
            "queue_s": round(s_queue / 1000.0, 2),
            "wall_s": round(s_wall / 1000.0, 1),
            "max_eval_streak": s_max,
            "top_domains": [d for d, _ in s_domains.most_common(3)],
            "steps": replay_steps,
        })
    session_summaries.sort(key=lambda s: s["started_at"], reverse=True)

    actions_list: list[dict[str, Any]] = []
    for ta, a in sorted(by_action.items(), key=lambda kv: kv[1]["count"], reverse=True):
        cnt = a["count"]
        err_rate = round(100.0 * a["err_count"] / cnt, 1) if cnt else 0.0
        p50 = pct(a["timings"], 50)
        p90 = pct(a["timings"], 90)
        mx = round(max(a["timings"]), 1) if a["timings"] else 0.0
        qp50 = pct(a["queues"], 50)
        wp50 = pct(a["walls"], 50)
        avg_b = int(sum(a["bytes"]) / cnt) if cnt else 0
        tot_s = round(sum(a["timings"]) / 1000.0, 1)
        by_src_out: dict[str, dict[str, Any]] = {}
        for sk, sb in a["by_source"].items():
            sc = sb["count"]
            if sc <= 0:
                continue
            by_src_out[sk] = {
                "count": sc,
                "err_count": sb["err_count"],
                "err_rate_pct": round(100.0 * sb["err_count"] / sc, 1),
                "p50_ms": pct(sb["timings"], 50),
                "p90_ms": pct(sb["timings"], 90),
                "max_ms": round(max(sb["timings"]), 1) if sb["timings"] else 0.0,
                "wall_p50_ms": pct(sb["walls"], 50),
                "queue_p50_ms": pct(sb["queues"], 50),
                "avg_bytes": int(sum(sb["bytes"]) / sc),
                "total_exec_s": round(sum(sb["timings"]) / 1000.0, 1),
                "has_int": bool(sb["timings"]),
            }
        actions_list.append({
            "tool_action": ta,
            "count": cnt,
            "err_count": a["err_count"],
            "err_rate_pct": err_rate,
            "p50_ms": p50,
            "p90_ms": p90,
            "max_ms": mx,
            "wall_p50_ms": wp50,
            "queue_p50_ms": qp50,
            "avg_bytes": avg_b,
            "total_exec_s": tot_s,
            "has_int": bool(a["timings"]),
            "backends": dict(a["backends"]),
            "error_codes": dict(a["error_codes"].most_common(5)),
            "top_domains": [d for d, _ in a["domains"].most_common(4)],
            "sources": dict(a["sources"]),
            "by_source": by_src_out,
        })

    eras_list: list[dict[str, Any]] = []
    for era_name in ("v2.x (Dec 17-19)", "v3.0-3.2 (Dec 20-26)", "v3.3 (Dec 27-29)", "v3.4+ (live)"):
        if era_name not in by_era:
            continue
        er = by_era[era_name]
        eras_list.append({
            "era": era_name,
            "calls": er["calls"],
            "err_rate_pct": round(100.0 * er["errs"] / er["calls"], 1) if er["calls"] else 0.0,
            "all_p50_ms": pct(er["timings"], 50),
            "eval_p50_ms": pct(er["eval_timings"], 50),
            "nav_p50_ms": pct(er["nav_timings"], 50),
            "new_tab_p50_ms": pct(er["new_tab_timings"], 50),
            "type_index_p50_ms": pct(er["type_index_timings"], 50),
            "click_index_p50_ms": pct(er["click_index_timings"], 50),
            "wall_p50_ms": pct(er["walls"], 50),
        })

    # Ranked RL recommendations
    recs: list[dict[str, Any]] = []
    for row in actions_list:
        ta = row["tool_action"]
        n = row["count"]
        p50 = row["p50_ms"]
        err_r = row["err_rate_pct"]
        err_c = row["err_count"]
        qp50 = row["queue_p50_ms"]
        avg_b = row["avg_bytes"]
        if p50 > 300 and n >= 3 and ta != "cu_script":
            recs.append({
                "id": f"slow_{ta.replace('.', '_')}",
                "severity": "high" if p50 >= 800 else "medium",
                "category": "latency",
                "impact_score": int(round(p50 * n / 1000.0)),
                "title": f"Speed up {ta} (p50 {round(p50)} ms)",
                "evidence": f"{n} calls · p50={p50} ms · p90={row['p90_ms']} ms · total={row['total_exec_s']}s",
                "suggested_fix": (
                    "Verify v3.4 direct tab-id fast path & single-pass index actions; batch >=3 calls in cu_script."
                    if ta.startswith("cu_chrome.")
                    else "Check phases_ms breakdown or prefer AX-only / dirty_crops."
                ),
            })
        if err_r >= 5.0 and n >= 5:
            recs.append({
                "id": f"flaky_{ta.replace('.', '_')}",
                "severity": "high" if err_r >= 15.0 else "medium",
                "category": "reliability",
                "impact_score": err_c * 12,
                "title": f"Fix reliability of {ta} ({err_r}% error rate)",
                "evidence": f"{err_c}/{n} failed · codes={row['error_codes']}",
                "suggested_fix": (
                    "Use returned upload candidates (trigger_selector/drop_selector) or cu_file_pick."
                    if ta == "cu_chrome.upload_file"
                    else ("Use cu_chrome(expect:...) instead of cu_wait on Chrome tabs." if ta == "cu_wait" else "Add pre-flight checks or clearer recovery hints.")
                ),
            })
        if qp50 > 150 and n >= 3:
            recs.append({
                "id": f"queue_{ta.replace('.', '_')}",
                "severity": "medium",
                "category": "contention",
                "impact_score": int(round(qp50 * n / 1000.0)),
                "title": f"Cut mutationGate wait on {ta} (q p50 {round(qp50)} ms)",
                "evidence": f"{n} native calls waited p50={qp50} ms behind mutationGate",
                "suggested_fix": "Use cu_chrome(action:'fill_fields') for multi-field forms instead of parallel type_index calls.",
            })
        if avg_b > 4096 and n >= 5:
            recs.append({
                "id": f"bloat_{ta.replace('.', '_')}",
                "severity": "low",
                "category": "tokens",
                "impact_score": int(avg_b * n / 1024),
                "title": f"Trim payload size on {ta} (avg {avg_b} B)",
                "evidence": f"{n} calls returned avg {avg_b} B",
                "suggested_fix": "Use compact:true / delta:true on dom_snapshot or retained AX reads.",
            })
    if max_eval_streak >= 4:
        recs.append({
            "id": "eval_streaks",
            "severity": "high",
            "category": "agent_batching",
            "impact_score": eval_streak_calls * 5,
            "title": f"Collapse cu_chrome.eval streaks into cu_script (max {max_eval_streak} in a row)",
            "evidence": f"{eval_streak_calls} calls sat inside consecutive eval streaks (>=3); LLM gap dominates wall time",
            "suggested_fix": "Combine >=3 sequential DOM reads/checks into one invoked IIFE or cu_script call.",
        })
    if osa_fallbacks > 0:
        recs.append({
            "id": "osa_fallback",
            "severity": "high",
            "category": "backend",
            "impact_score": osa_fallbacks * 10,
            "title": f"Eliminate /usr/bin/osascript fallbacks ({osa_fallbacks} calls)",
            "evidence": f"{osa_fallbacks} calls fell back from warm --osa-worker to subprocess osascript",
            "suggested_fix": "Inspect worker stderr/compile failures and keep TANDEM_OSA_MODE=inproc.",
        })
    recs.sort(key=lambda r: r["impact_score"], reverse=True)

    by_client_list: list[dict[str, Any]] = []
    for cid, cb in sorted(by_client.items(), key=lambda kv: kv[1]["calls"], reverse=True):
        streak_total = cb["eval_streak_calls"]
        for crun in cb["eval_runs"].values():
            if crun >= 3:
                streak_total += crun
        cc = cb["calls"]
        by_client_list.append({
            "client": cid,
            "calls": cc,
            "ok_rate_pct": round(100.0 * (cc - cb["err_count"]) / cc, 1) if cc else 0.0,
            "p50_ms": pct(cb["timings"], 50),
            "eval_streak_calls": streak_total,
        })
    net_savings = compute_net_savings(events, nested_flags=nested_flags)

    return {
        "schema": "tandem-rl-digest-v1",
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "kpis": {
            "total_calls": total_calls,
            "native_calls": native_calls,
            "backfill_calls": backfill_calls,
            "nested_script_calls": nested_script_calls,
            "sessions": len(sessions_map),
            "ok_rate_pct": round(100.0 * (total_calls - err_calls) / total_calls, 1) if total_calls else 0.0,
            "err_calls": err_calls,
            "p50_ms": pct(all_int_timings, 50),
            "p90_ms": pct(all_int_timings, 90),
            "total_exec_s": round(total_exec_ms / 1000.0, 1),
            "total_queue_s": round(total_queue_ms / 1000.0, 1),
            "total_wall_s": round(total_wall_ms / 1000.0, 1),
            "total_think_min": round(total_think_ms / 60_000.0, 1),
            "max_eval_streak": max_eval_streak,
            "eval_streak_calls": eval_streak_calls,
            "retry_attempts": retry_attempts,
            "retry_recovery_pct": round(100.0 * retry_successes / retry_attempts, 1) if retry_attempts else 0.0,
            "osa_fallbacks": osa_fallbacks,
        },
        "eras": eras_list,
        "actions": actions_list,
        "ngrams": [{"transition": k, "count": v} for k, v in ngrams.most_common(20)],
        "error_funnel": [{"tool_action": ta, "error_code": ec, "count": c} for (ta, ec), c in err_funnel.most_common(25)],
        "streak_dist": [{"length": k, "count": v} for k, v in sorted(streak_dist.items())],
        "top_domains": [{"domain": d, "count": c} for d, c in domains_cnt.most_common(20)],
        "recommendations": recs,
        "by_client": by_client_list,
        "net_savings": net_savings,
        "sessions": session_summaries[:80],
    }


def write_playbook(digest: dict[str, Any]) -> None:
    k = digest["kpis"]
    fast = [a for a in digest["actions"] if a["has_int"] and a["p50_ms"] <= 150 and a["count"] >= 2][:6]
    slow = [a for a in digest["actions"] if a["has_int"] and a["p50_ms"] >= 350 and a["count"] >= 3][:6]
    flaky = [a for a in digest["actions"] if a["err_rate_pct"] >= 5.0 and a["count"] >= 5][:6]
    lines = [
        "# Tandem RL Playbook (Auto-Generated)",
        "",
        f"Updated: `{digest['generated_at']}` · Calls: **{k['total_calls']}** "
        f"(native `{k['native_calls']}`, backfill `{k['backfill_calls']}`) · "
        f"Sessions: **{k['sessions']}** · OK rate: **{k['ok_rate_pct']}%** · "
        f"Exec p50/p90: **`{k['p50_ms']}` / `{k['p90_ms']}` ms**",
        "",
        "## Time Split",
        f"- LLM think / inter-call gap: **`{k['total_think_min']}` min** (batch >=3 calls in `cu_script`!)",
        f"- Tool wall time: **`{round(k['total_wall_s']/60, 1)}` min** · Internal Tandem exec: **`{round(k['total_exec_s']/60, 1)}` min** · `mutationGate` queue: **`{k['total_queue_s']}` s**",
        "",
        "## Fastest Verified Paths",
    ]
    for a in fast:
        lines.append(f"- `{a['tool_action']}` — p50 **`{a['p50_ms']}` ms**, err `{a['err_rate_pct']}%` (`n={a['count']}`)")
    lines.extend(["", "## Slowest Bottlenecks"])
    for a in slow:
        lines.append(f"- `{a['tool_action']}` — p50 **`{a['p50_ms']}` ms** (p90 `{a['p90_ms']}` ms), total `{a['total_exec_s']}s` (`n={a['count']}`)")
    lines.extend(["", "## Flakiest Actions"])
    for a in flaky:
        lines.append(f"- `{a['tool_action']}` — **`{a['err_rate_pct']}%`** error (`{a['err_count']}/{a['count']}`), codes `{a['error_codes']}`")
    lines.extend(["", "## Top RL Backlog Actions"])
    for r in digest["recommendations"][:8]:
        lines.append(f"- **[{r['severity'].upper()} · score {r['impact_score']}]** {r['title']} — {r['suggested_fix']}")
    ns = digest.get("net_savings") or {}
    if ns:
        lines.extend(["", "## Net Savings (Conservative)"])
        for label, key in (("24h", "day"), ("7d", "week"), ("30d", "month")):
            w = ns.get(key) or {}
            lines.append(
                f"- **{label}:** net `{w.get('net_seconds', 0)}s` (saved `{w.get('seconds_saved', 0)}s` − spent `{w.get('seconds_spent', 0)}s`), "
                f"net `{w.get('net_tokens', 0)}` tok (`n={w.get('calls', 0)}`)"
            )
    clients = digest.get("by_client") or []
    if clients:
        lines.extend(["", "## By Agent Client"])
        for c in clients[:8]:
            lines.append(
                f"- `{c['client']}` — `n={c['calls']}`, ok `{c['ok_rate_pct']}%`, p50 **`{c['p50_ms']}` ms**, streak calls `{c['eval_streak_calls']}`"
            )
    lines.extend([
        "",
        "## Operational Rules",
        "- Combine >=3 sequential `cu_chrome.eval` calls into one invoked IIFE or `cu_script`.",
        "- Use `cu_chrome(action:'fill_fields', fields:[...])` instead of parallel `type_index` calls.",
        "- Use `cu_chrome(expect:...)` instead of `cu_wait` when automating Chrome tabs.",
        "- On `upload_file` `NO_FILE_INPUT`, inspect returned `candidates` (`trigger_selector` / `drop_selector`).",
        "",
    ])
    safe_write_text(PLAYBOOK_PATH, "\n".join(lines), mode=0o600)


DASHBOARD_HTML_TEMPLATE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tandem PostHog — Telemetry &amp; RL Loop</title>
<style>
:root{
  --bg:#f5f4f0;--card:#ffffff;--ink:#141413;--muted:#5c5a54;--line:#e2ded6;
  --accent:#2b5c4f;--accent-soft:#e6efec;--warn:#a65b00;--warn-soft:#fbf2e4;
  --bad:#a62c2b;--bad-soft:#f9e9e8;--good:#256b43;--good-soft:#e7f3ec;
  --bar1:#2b5c4f;--bar2:#7a9e93;--bar3:#c99649;--bar4:#a62c2b;--shadow:0 1px 2px rgba(20,20,19,.05);
}
@media (prefers-color-scheme:dark){
  :root{
    --bg:#161614;--card:#1f1f1c;--ink:#f2efe9;--muted:#a9a59b;--line:#33322e;
    --accent:#66b8a0;--accent-soft:#1f332d;--warn:#e5a44d;--warn-soft:#332818;
    --bad:#e87473;--bad-soft:#361e1e;--good:#6bc490;--good-soft:#1c3124;
    --bar1:#66b8a0;--bar2:#4c7a6d;--bar3:#d99a45;--bar4:#e87473;--shadow:none;
  }
}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif}
.wrap{max-width:1240px;margin:0 auto;padding:20px 18px 48px}
header{display:flex;flex-wrap:wrap;gap:12px;align-items:baseline;justify-content:space-between;border-bottom:1px solid var(--line);padding-bottom:12px;margin-bottom:16px}
h1{font-size:20px;margin:0;letter-spacing:-.02em}
.sub{color:var(--muted);font-size:12px}
.tabs{display:flex;flex-wrap:wrap;gap:6px;margin-bottom:16px}
.tab{border:1px solid var(--line);background:var(--card);color:var(--ink);padding:7px 13px;border-radius:8px;cursor:pointer;font-size:13px;font-weight:500}
.tab.active{background:var(--accent);border-color:var(--accent);color:#fff}
@media (prefers-color-scheme:dark){.tab.active{color:#111}}
.panel{display:none}.panel.active{display:block}
.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:10px;margin-bottom:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:13px 14px;box-shadow:var(--shadow)}
.kpi-label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.04em}
.kpi-val{font-size:22px;font-weight:650;margin-top:3px;letter-spacing:-.02em}
.kpi-note{font-size:11px;color:var(--muted);margin-top:2px}
.grid2{display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:12px;margin-bottom:14px}
h2{font-size:14px;margin:0 0 10px;font-weight:650}
.tbl-wrap{overflow-x:auto;border:1px solid var(--line);border-radius:10px;background:var(--card)}
table{width:100%;border-collapse:collapse;font-size:12.5px}
th,td{padding:8px 10px;text-align:left;border-bottom:1px solid var(--line);white-space:nowrap}
th{color:var(--muted);font-weight:600;font-size:11.5px;cursor:pointer;user-select:none;background:var(--card);position:sticky;top:0}
tr:last-child td{border-bottom:none}
.num{text-align:right;font-variant-numeric:tabular-nums}
.badge{display:inline-block;padding:2px 7px;border-radius:999px;font-size:11px;font-weight:600}
.b-fast{background:var(--good-soft);color:var(--good)}
.b-mid{background:var(--accent-soft);color:var(--accent)}
.b-slow{background:var(--warn-soft);color:var(--warn)}
.b-flaky{background:var(--bad-soft);color:var(--bad)}
.filters{display:flex;flex-wrap:wrap;gap:8px;margin-bottom:10px;align-items:center}
input,select,textarea{background:var(--card);color:var(--ink);border:1px solid var(--line);border-radius:7px;padding:6px 9px;font:inherit;font-size:12.5px}
.split-bar{display:flex;height:22px;border-radius:6px;overflow:hidden;border:1px solid var(--line);margin:8px 0}
.legend{display:flex;flex-wrap:wrap;gap:12px;font-size:12px;color:var(--muted)}
.dot{display:inline-block;width:9px;height:9px;border-radius:2px;margin-right:5px;vertical-align:middle}
.rec{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:12px 14px;margin-bottom:10px}
.rec-top{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:center}
.rec-title{font-weight:650;font-size:13.5px}
.rec-ev{font-size:12px;color:var(--muted);margin:4px 0;overflow-wrap:anywhere;word-break:break-word}
.rec-fix{font-size:12.5px;margin:4px 0 8px}
.choice-row{display:flex;flex-wrap:wrap;gap:6px;align-items:center}
.cbtn{border:1px solid var(--line);background:var(--bg);color:var(--ink);border-radius:6px;padding:4px 10px;font-size:12px;cursor:pointer}
.cbtn.sel{background:var(--accent);border-color:var(--accent);color:#fff}
@media (prefers-color-scheme:dark){.cbtn.sel{color:#111}}
.rec textarea{width:100%;margin-top:7px;min-height:42px;resize:vertical}
.actions-bar{display:flex;flex-wrap:wrap;gap:8px;margin-bottom:12px;align-items:center}
.btn{border:1px solid var(--accent);background:var(--accent);color:#fff;padding:6px 12px;border-radius:7px;cursor:pointer;font-size:12.5px;font-weight:600}
@media (prefers-color-scheme:dark){.btn{color:#111}}
.btn-ghost{background:var(--card);color:var(--ink);border-color:var(--line)}
.sess-layout{display:grid;grid-template-columns:300px 1fr;gap:12px}
@media (max-width:860px){.sess-layout{grid-template-columns:1fr}}
.sess-list{max-height:580px;overflow-y:auto;border:1px solid var(--line);border-radius:10px;background:var(--card)}
.sess-item{padding:9px 11px;border-bottom:1px solid var(--line);cursor:pointer;font-size:12px}
.sess-item:hover,.sess-item.active{background:var(--accent-soft)}
.wf-row{display:grid;grid-template-columns:180px 1fr 78px;gap:8px;align-items:center;padding:4px 0;font-size:12px;border-bottom:1px dashed var(--line)}
.wf-track{height:14px;background:var(--bg);border-radius:4px;overflow:hidden;display:flex}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11.5px}
.muted{color:var(--muted)}
</style>
</head>
<body>
<div class="wrap">
  <header>
    <div>
      <h1>Tandem PostHog</h1>
      <div class="sub" id="subtitle"></div>
    </div>
    <div class="sub mono">privacy: hostname-only · zero CDN · local Warm Paper</div>
  </header>

  <nav class="tabs" role="tablist">
    <button class="tab active" data-tab="overview">Overview &amp; Releases</button>
    <button class="tab" data-tab="insights">Insights (Latency)</button>
    <button class="tab" data-tab="paths">Paths &amp; Error Funnels</button>
    <button class="tab" data-tab="replay">Session Replay</button>
    <button class="tab" data-tab="backlog">RL Autopilot Backlog</button>
  </nav>

  <section id="tab-overview" class="panel active">
    <div class="kpis" id="kpi-grid"></div>
    <div class="card" style="margin-bottom:14px">
      <h2>Where Time Actually Went</h2>
      <div class="split-bar" id="time-split"></div>
      <div class="legend" id="time-legend"></div>
    </div>
    <div class="grid2">
      <div class="card">
        <h2>Release Impact (p50 ms by Era)</h2>
        <div id="era-chart"></div>
      </div>
      <div class="card">
        <h2>Top Domains (Hostname Only)</h2>
        <div id="domain-chart"></div>
      </div>
    </div>
    <div class="grid2">
      <div class="card">
        <h2>Net Savings (Conservative · 120s outlier cap)</h2>
        <div id="net-savings-box"></div>
      </div>
      <div class="card">
        <h2>By Agent Client</h2>
        <div id="client-box"></div>
      </div>
    </div>
  </section>

  <section id="tab-insights" class="panel">
    <div class="filters">
      <input id="f-search" placeholder="Filter tool.action…" style="min-width:190px">
      <select id="f-status">
        <option value="all">All statuses</option>
        <option value="fast">Fast (&le;150 ms)</option>
        <option value="slow">Slow (&gt;350 ms)</option>
        <option value="flaky">Flaky (&ge;5% err)</option>
      </select>
      <select id="f-source">
        <option value="all">All sources</option>
        <option value="native_telemetry">Live v3.4+ native</option>
        <option value="transcript_backfill">Transcript backfill</option>
      </select>
    </div>
    <div class="tbl-wrap">
      <table id="insights-table">
        <thead><tr>
          <th data-sort="tool_action">tool.action</th>
          <th data-sort="count" class="num">N</th>
          <th data-sort="err_rate_pct" class="num">Err %</th>
          <th data-sort="p50_ms" class="num">Int p50</th>
          <th data-sort="p90_ms" class="num">Int p90</th>
          <th data-sort="max_ms" class="num">Max</th>
          <th data-sort="queue_p50_ms" class="num">Queue p50</th>
          <th data-sort="avg_bytes" class="num">Avg Bytes</th>
          <th data-sort="total_exec_s" class="num">Exec s</th>
          <th>Health</th>
        </tr></thead>
        <tbody></tbody>
      </table>
    </div>
  </section>

  <section id="tab-paths" class="panel">
    <div class="grid2">
      <div class="card">
        <h2>Top Call Transitions (N-grams)</h2>
        <div id="ngrams-list"></div>
      </div>
      <div class="card">
        <h2>Error Funnel (tool.action + error_code)</h2>
        <div id="err-funnel"></div>
      </div>
    </div>
    <div class="card">
      <h2>Consecutive cu_chrome.eval Streak Distribution (&ge;3)</h2>
      <div id="streak-chart"></div>
    </div>
  </section>

  <section id="tab-replay" class="panel">
    <div class="filters">
      <input id="s-search" placeholder="Search session ID or domain…" style="min-width:240px">
      <span class="sub" id="s-count"></span>
    </div>
    <div class="sess-layout">
      <div class="sess-list" id="sess-list"></div>
      <div class="card">
        <h2 id="wf-title">Select a session</h2>
        <div class="sub" id="wf-meta" style="margin-bottom:8px"></div>
        <div id="wf-rows" style="max-height:510px;overflow-y:auto"></div>
      </div>
    </div>
  </section>

  <section id="tab-backlog" class="panel">
    <div class="actions-bar">
      <button class="btn" id="btn-copy">Copy as Markdown</button>
      <button class="btn btn-ghost" id="btn-dl">Download .md</button>
      <span class="sub" id="fb-status">Decisions saved locally in this browser.</span>
    </div>
    <div id="backlog-list"></div>
  </section>
</div>

<script id="digest-data" type="application/json">__DIGEST_JSON__</script>
<script>
const D = JSON.parse(document.getElementById('digest-data').textContent);
const STORE_KEY = 'tandem_posthog_backlog_v1';
let sortKey = 'count', sortDir = -1;

function esc(s){
  return String(s == null ? '' : s)
    .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
    .replace(/"/g,'&quot;').replace(/'/g,'&#39;');
}
function loadFB(){
  try { return JSON.parse(localStorage.getItem(STORE_KEY) || '{}'); } catch(_) { return {}; }
}
function saveFB(obj){
  try { localStorage.setItem(STORE_KEY, JSON.stringify(obj)); } catch(_) {}
}

document.querySelectorAll('.tab').forEach(btn => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
    document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
    btn.classList.add('active');
    document.getElementById('tab-' + btn.dataset.tab).classList.add('active');
  });
});

const K = D.kpis;
document.getElementById('subtitle').textContent =
  `Generated ${D.generated_at} · ${K.total_calls} calls (${K.native_calls} native v3.4+, ${K.backfill_calls} backfilled) · ${K.sessions} sessions`;

const kpiCards = [
  ['Total Calls', K.total_calls.toLocaleString(), `${K.native_calls} native · ${K.backfill_calls} backfill`],
  ['OK Rate', `${K.ok_rate_pct}%`, `${K.err_calls} errors · retry fix ${K.retry_recovery_pct}%`],
  ['Exec p50 / p90', `${K.p50_ms} / ${K.p90_ms} ms`, `${K.total_exec_s}s internal exec`],
  ['mutationGate Queue', `${K.total_queue_s}s`, `total serial wait (native)`],
  ['LLM Think Gap', `${K.total_think_min} min`, `batch in cu_script to cut`],
  ['Max Eval Streak', K.max_eval_streak, `${K.eval_streak_calls} calls in >=3 streaks`],
  ['OSA Fallbacks', K.osa_fallbacks, `subprocess osascript count`],
];
document.getElementById('kpi-grid').innerHTML = kpiCards.map(([l,v,n]) =>
  `<div class="card"><div class="kpi-label">${esc(l)}</div><div class="kpi-val">${esc(v)}</div><div class="kpi-note">${esc(n)}</div></div>`
).join('');

// Time split bar
const thinkS = K.total_think_min * 60;
const execS = K.total_exec_s;
const queueS = K.total_queue_s;
const otherWallS = Math.max(0, K.total_wall_s - execS - queueS);
const sumS = Math.max(1, thinkS + execS + queueS + otherWallS);
document.getElementById('time-split').innerHTML = [
  [thinkS, 'var(--bar3)', 'LLM Think Gap'],
  [otherWallS, 'var(--bar2)', 'Host/MCP Wall Overhead'],
  [execS, 'var(--bar1)', 'Tandem Internal Exec'],
  [queueS, 'var(--bar4)', 'mutationGate Queue'],
].map(([v,c,t]) => `<div title="${esc(t)}: ${v.toFixed(1)}s" style="width:${(100*v/sumS).toFixed(2)}%;background:${c}"></div>`).join('');
document.getElementById('time-legend').innerHTML = [
  ['var(--bar3)', `LLM Think Gap (${(thinkS/60).toFixed(1)}m)`],
  ['var(--bar2)', `Host/MCP Overhead (${(otherWallS/60).toFixed(1)}m)`],
  ['var(--bar1)', `Tandem Exec (${(execS/60).toFixed(1)}m)`],
  ['var(--bar4)', `Queue Wait (${queueS.toFixed(1)}s)`],
].map(([c,t]) => `<span><span class="dot" style="background:${c}"></span>${esc(t)}</span>`).join('');

function renderHBars(elId, rows, labelKey, valKey, unit, colorVar){
  const el = document.getElementById(elId);
  if (!rows.length){ el.innerHTML = '<div class="muted">No data yet.</div>'; return; }
  const maxV = Math.max(1, ...rows.map(r => Number(r[valKey] || 0)));
  el.innerHTML = rows.map(r => {
    const v = Number(r[valKey] || 0);
    const w = Math.max(2, (100 * v / maxV)).toFixed(1);
    return `<div style="display:grid;grid-template-columns:165px 1fr 78px;gap:8px;align-items:center;padding:4px 0;font-size:12px">
      <div class="mono" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(r[labelKey])}">${esc(r[labelKey])}</div>
      <div style="height:12px;background:var(--bg);border-radius:4px;overflow:hidden"><div style="width:${w}%;height:100%;background:${colorVar}"></div></div>
      <div class="num mono">${esc(v)}${esc(unit)}</div>
    </div>`;
  }).join('');
}

// Era chart (grouped eval p50 vs all p50)
const nsEl = document.getElementById('net-savings-box');
if (nsEl && D.net_savings) {
  const fmtS = s => Math.abs(s) >= 60 ? `${s>=0?'+':''}${(s/60).toFixed(1)}m` : `${s>=0?'+':''}${Number(s).toFixed(1)}s`;
  const fmtT = t => Math.abs(t) >= 1000 ? `${t>=0?'+':''}${(t/1000).toFixed(1)}k` : `${t>=0?'+':''}${t}`;
  nsEl.innerHTML = [['24h','day'],['7d','week'],['30d','month']].map(([lbl,k]) => {
    const w = D.net_savings[k] || {calls:0,net_seconds:0,net_tokens:0,seconds_saved:0,seconds_spent:0};
    return `<div style="display:flex;justify-content:space-between;padding:6px 0;border-bottom:1px dashed var(--line);font-size:12.5px">
      <strong>${lbl}</strong>
      <span class="mono">${fmtS(w.net_seconds)} · ${fmtT(w.net_tokens)} tok <span class="muted">(n=${w.calls})</span></span>
    </div>`;
  }).join('');
}
const cliEl = document.getElementById('client-box');
if (cliEl) {
  const clients = D.by_client || [];
  cliEl.innerHTML = clients.length ? clients.map(c =>
    `<div style="display:flex;justify-content:space-between;padding:6px 0;border-bottom:1px dashed var(--line);font-size:12.5px">
      <span class="mono"><strong>${esc(c.client)}</strong></span>
      <span class="mono muted">n=${c.calls} · ok ${c.ok_rate_pct}% · p50 ${c.p50_ms}ms</span>
    </div>`
  ).join('') : '<div class="muted">No client attribution yet.</div>';
}
const eraEl = document.getElementById('era-chart');
if (!D.eras.length) {
  eraEl.innerHTML = '<div class="muted">No era data yet.</div>';
} else {
  const maxE = Math.max(100, ...D.eras.map(e => Math.max(e.eval_p50_ms, e.all_p50_ms, e.new_tab_p50_ms)));
  eraEl.innerHTML = D.eras.map(e => {
    const b = (v, c, lbl) => v > 0
      ? `<div style="display:grid;grid-template-columns:80px 1fr 58px;gap:6px;align-items:center;font-size:11px;margin:2px 0">
          <span class="muted">${lbl}</span>
          <div style="height:9px;background:var(--bg);border-radius:3px;overflow:hidden"><div style="width:${Math.max(2,100*v/maxE).toFixed(1)}%;height:100%;background:${c}"></div></div>
          <span class="num mono">${v}ms</span>
        </div>` : '';
    return `<div style="padding:7px 0;border-bottom:1px dashed var(--line)">
      <div style="display:flex;justify-content:space-between;font-size:12px;font-weight:600">
        <span>${esc(e.era)}</span><span class="muted mono">n=${e.calls} · err=${e.err_rate_pct}%</span>
      </div>
      ${b(e.all_p50_ms, 'var(--bar2)', 'all p50')}
      ${b(e.eval_p50_ms, 'var(--bar1)', 'eval p50')}
      ${b(e.new_tab_p50_ms, 'var(--bar3)', 'new_tab')}
      ${b(e.type_index_p50_ms, 'var(--bar4)', 'type_index')}
    </div>`;
  }).join('');
}
renderHBars('domain-chart', D.top_domains.slice(0, 12), 'domain', 'count', '', 'var(--bar1)');

function healthBadge(r){
  if (r.err_rate_pct >= 10 && r.count >= 5) return '<span class="badge b-flaky">Flaky</span>';
  if (r.has_int && r.p50_ms > 500) return '<span class="badge b-slow">Slow</span>';
  if (r.err_rate_pct >= 5 && r.count >= 5) return '<span class="badge b-slow">Watch</span>';
  if (r.has_int && r.p50_ms <= 150) return '<span class="badge b-fast">Fast</span>';
  return '<span class="badge b-mid">OK</span>';
}

function renderInsights(){
  const q = document.getElementById('f-search').value.trim().toLowerCase();
  const st = document.getElementById('f-status').value;
  const src = document.getElementById('f-source').value;
  let rows = D.actions
    .filter(r => {
      if (q && !r.tool_action.toLowerCase().includes(q)) return false;
      if (src !== 'all' && !(r.by_source && r.by_source[src])) return false;
      return true;
    })
    .map(r => (src !== 'all' && r.by_source && r.by_source[src]) ? Object.assign({}, r, r.by_source[src]) : r)
    .filter(r => {
      if (st === 'fast' && !(r.has_int && r.p50_ms <= 150)) return false;
      if (st === 'slow' && !(r.has_int && r.p50_ms > 350)) return false;
      if (st === 'flaky' && !(r.err_rate_pct >= 5 && r.count >= 5)) return false;
      return true;
    });
  rows.sort((a,b) => {
    const va = a[sortKey], vb = b[sortKey];
    if (typeof va === 'string') return sortDir * va.localeCompare(vb);
    return sortDir * ((va || 0) - (vb || 0));
  });
  document.querySelector('#insights-table tbody').innerHTML = rows.map(r => `<tr>
    <td class="mono">${esc(r.tool_action)}</td>
    <td class="num">${r.count}</td>
    <td class="num">${r.err_rate_pct}%</td>
    <td class="num mono">${r.has_int ? r.p50_ms + 'ms' : '-'}</td>
    <td class="num mono">${r.has_int ? r.p90_ms + 'ms' : '-'}</td>
    <td class="num mono">${r.has_int ? r.max_ms + 'ms' : '-'}</td>
    <td class="num mono">${r.queue_p50_ms > 0 ? r.queue_p50_ms + 'ms' : '-'}</td>
    <td class="num mono">${r.avg_bytes}B</td>
    <td class="num mono">${r.total_exec_s}s</td>
    <td>${healthBadge(r)}</td>
  </tr>`).join('');
}
document.querySelectorAll('#insights-table th[data-sort]').forEach(th => {
  th.addEventListener('click', () => {
    const k = th.dataset.sort;
    if (sortKey === k) sortDir *= -1; else { sortKey = k; sortDir = k === 'tool_action' ? 1 : -1; }
    renderInsights();
  });
});
['f-search','f-status','f-source'].forEach(id => document.getElementById(id).addEventListener('input', renderInsights));
renderInsights();

// Paths & Error Funnels
renderHBars('ngrams-list', D.ngrams.slice(0, 14), 'transition', 'count', 'x', 'var(--bar1)');
renderHBars('err-funnel', D.error_funnel.slice(0, 14).map(e => ({label: `${e.tool_action} [${e.error_code}]`, count: e.count})), 'label', 'count', 'x', 'var(--bar4)');
renderHBars('streak-chart', D.streak_dist.map(s => ({label: `streak len ${s.length}`, count: s.count})), 'label', 'count', 'x', 'var(--bar3)');

// Session Replay
let activeSid = D.sessions.length ? D.sessions[0].session_id : null;
function renderSessions(){
  const q = document.getElementById('s-search').value.trim().toLowerCase();
  const filtered = D.sessions.filter(s =>
    !q || s.session_id.toLowerCase().includes(q) || (s.top_domains || []).join(',').toLowerCase().includes(q)
  );
  document.getElementById('s-count').textContent = `${filtered.length} sessions`;
  document.getElementById('sess-list').innerHTML = filtered.map(s => `
    <div class="sess-item ${s.session_id === activeSid ? 'active' : ''}" data-sid="${esc(s.session_id)}">
      <div style="display:flex;justify-content:space-between;font-weight:600">
        <span class="mono">${esc(s.session_id)}</span>
        <span class="muted">${esc(s.source === 'native_telemetry' ? 'live' : 'hist')}</span>
      </div>
      <div class="muted">${esc(s.started_at)} · ${s.calls} calls · ${s.errors} err · maxEval=${s.max_eval_streak}</div>
      <div class="mono muted">${esc((s.top_domains || []).join(', '))}</div>
    </div>`).join('');
  document.querySelectorAll('.sess-item').forEach(el => {
    el.addEventListener('click', () => { activeSid = el.dataset.sid; renderSessions(); renderWaterfall(); });
  });
}
function renderWaterfall(){
  const s = D.sessions.find(x => x.session_id === activeSid);
  if (!s){ document.getElementById('wf-title').textContent = 'No sessions'; document.getElementById('wf-rows').innerHTML = ''; return; }
  document.getElementById('wf-title').textContent = `Session ${s.session_id} (${s.version})`;
  document.getElementById('wf-meta').textContent = `${s.started_at} · ${s.calls} calls · ${s.errors} errs · exec=${s.exec_s}s · queue=${s.queue_s}s · domains=${(s.top_domains||[]).join(', ')}`;
  const maxMs = Math.max(200, ...s.steps.map(st => Math.max(st.t_ms + st.q_ms, st.w_ms)));
  document.getElementById('wf-rows').innerHTML = s.steps.map(st => {
    const qPct = Math.min(100, (100 * st.q_ms / maxMs)).toFixed(1);
    const tPct = Math.min(100 - qPct, Math.max(1.5, (100 * (st.t_ms || st.w_ms) / maxMs))).toFixed(1);
    const barCol = st.ok ? 'var(--bar1)' : 'var(--bar4)';
    const prefix = st.in_script ? '↳ ' : '';
    const label = `${prefix}${st.seq}. ${st.ta}${st.domain ? ' · ' + st.domain : ''}`;
    return `<div class="wf-row" title="${esc(st.ts)} ${esc(st.backend)} ${esc(st.ec)} gap=${st.gap_ms}ms bytes=${st.bytes}">
      <div class="mono" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(label)}</div>
      <div class="wf-track">
        <div style="width:${qPct}%;background:var(--bar3)"></div>
        <div style="width:${tPct}%;background:${barCol}"></div>
      </div>
      <div class="num mono">${st.t_ms > 0 ? st.t_ms + 'ms' : (st.w_ms > 0 ? '~' + st.w_ms + 'ms' : '-')}${st.ok ? '' : ' !'}</div>
    </div>`;
  }).join('');
}
document.getElementById('s-search').addEventListener('input', renderSessions);
renderSessions();
renderWaterfall();

// RL Autopilot Backlog with feedback persistence + markdown export
function renderBacklog(){
  const fb = loadFB();
  const el = document.getElementById('backlog-list');
  if (!D.recommendations.length){
    el.innerHTML = '<div class="card muted">No open RL recommendations — everything is fast and healthy.</div>';
    return;
  }
  el.innerHTML = D.recommendations.map(r => {
    const st = fb[r.id] || {choice:'', comment:''};
    const sevClass = r.severity === 'high' ? 'b-flaky' : (r.severity === 'medium' ? 'b-slow' : 'b-mid');
    const cbtn = (val, lbl) => `<button class="cbtn ${st.choice === val ? 'sel' : ''}" data-id="${esc(r.id)}" data-val="${val}">${lbl}</button>`;
    return `<div class="rec">
      <div class="rec-top">
        <span class="rec-title">${esc(r.title)}</span>
        <span><span class="badge ${sevClass}">${esc(r.severity.toUpperCase())}</span> <span class="badge b-mid">score ${r.impact_score}</span></span>
      </div>
      <div class="rec-ev mono">${esc(r.evidence)}</div>
      <div class="rec-fix">${esc(r.suggested_fix)}</div>
      <div class="choice-row">${cbtn('approve','Approve')}${cbtn('defer','Defer')}${cbtn('done','Done')}</div>
      <textarea data-cid="${esc(r.id)}" placeholder="Notes / target commit…">${esc(st.comment || '')}</textarea>
    </div>`;
  }).join('');
  el.querySelectorAll('.cbtn').forEach(btn => {
    btn.addEventListener('click', () => {
      const f = loadFB();
      const id = btn.dataset.id;
      f[id] = f[id] || {choice:'', comment:''};
      f[id].choice = f[id].choice === btn.dataset.val ? '' : btn.dataset.val;
      saveFB(f);
      renderBacklog();
    });
  });
  el.querySelectorAll('textarea').forEach(ta => {
    ta.addEventListener('input', () => {
      const f = loadFB();
      const id = ta.dataset.cid;
      f[id] = f[id] || {choice:'', comment:''};
      f[id].comment = ta.value;
      saveFB(f);
    });
  });
}
function exportMarkdown(){
  const fb = loadFB();
  const lines = ['# Tandem PostHog RL Backlog Decisions', '', `Generated: ${D.generated_at}`, ''];
  D.recommendations.forEach(r => {
    const st = fb[r.id] || {};
    lines.push(`- **[${(st.choice || 'undecided').toUpperCase()}]** (${r.severity}, score ${r.impact_score}) ${r.title}`);
    lines.push(`  - Evidence: ${r.evidence}`);
    lines.push(`  - Fix: ${r.suggested_fix}`);
    if (st.comment) lines.push(`  - Note: ${st.comment}`);
  });
  return lines.join('\n') + '\n';
}
document.getElementById('btn-copy').addEventListener('click', async () => {
  const md = exportMarkdown();
  try { await navigator.clipboard.writeText(md); document.getElementById('fb-status').textContent = 'Copied Markdown to clipboard.'; }
  catch(_) { document.getElementById('fb-status').textContent = 'Clipboard blocked — use Download .md.'; }
});
document.getElementById('btn-dl').addEventListener('click', () => {
  const blob = new Blob([exportMarkdown()], {type:'text/markdown'});
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = 'tandem-rl-backlog.md';
  a.click();
});
renderBacklog();
</script>
</body>
</html>
"""


def render_dashboard(digest: dict[str, Any]) -> None:
    safe_json = json.dumps(digest, separators=(",", ":")).replace("</", "<\\/")
    html = DASHBOARD_HTML_TEMPLATE.replace("__DIGEST_JSON__", safe_json)
    safe_write_text(DASHBOARD_PATH, html, mode=0o600)


def main() -> int:
    ap = argparse.ArgumentParser(description="Tandem PostHog local analytics & RL dashboard")
    ap.add_argument("--sync", action="store_true", default=False, help="Backfill Antigravity transcripts before rendering")
    ap.add_argument("--no-sync", action="store_true", default=False, help="Skip transcript backfill")
    ap.add_argument("--open", action="store_true", default=False, help="Open dashboard.html in default browser")
    ap.add_argument("--since", type=str, default=None, help="Time window filter (e.g. 24h, 7d, 30d)")
    ap.add_argument("--json", action="store_true", default=False, help="Print digest JSON to stdout")
    args = ap.parse_args()

    since_sec: float | None = None
    if args.since is not None:
        since_sec = parse_since_seconds(args.since)
        if since_sec is None:
            print(f"Invalid --since duration '{args.since}'. Expected e.g. 90m, 24h, 7d, 30d.", file=sys.stderr)
            return 2

    ensure_dirs()
    do_sync = not args.no_sync and (args.sync or not BACKFILL_PATH.exists())
    convos, backfilled = (0, 0)
    if do_sync:
        convos, backfilled = sync_transcript_backfill()

    events = load_events(since_sec=since_sec)
    digest = analyze_events(events)

    if since_sec is None:
        safe_write_text(DIGEST_PATH, json.dumps(digest, indent=2) + "\n", mode=0o600)
        write_playbook(digest)
        render_dashboard(digest)

    if args.json:
        print(json.dumps(digest, indent=2))
    else:
        k = digest["kpis"]
        sync_note = f" (synced {backfilled} events from {convos} transcripts)" if do_sync else ""
        print(f"Tandem PostHog ready{sync_note}")
        print(f"  calls={k['total_calls']} (native={k['native_calls']}, backfill={k['backfill_calls']}) sessions={k['sessions']} ok={k['ok_rate_pct']}% p50={k['p50_ms']}ms p90={k['p90_ms']}ms")
        print(f"  dashboard: {DASHBOARD_PATH}")
        print(f"  playbook:  {PLAYBOOK_PATH}")
        print(f"  digest:    {DIGEST_PATH}")

    if args.open:
        subprocess.run(["open", str(DASHBOARD_PATH)], check=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

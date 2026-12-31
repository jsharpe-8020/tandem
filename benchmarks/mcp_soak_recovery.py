#!/usr/bin/env python3
"""Stdio-MCP soak, framing, and local-fixture recovery harness for Tandem.

Inspired by magic-scraper's examples/mcp_recovery.py and mcp_soak.py.
Uses only Python stdlib.
"""

from __future__ import annotations

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import threading
import time

REPO_DIR = Path(__file__).resolve().parent.parent
DEFAULT_BIN = REPO_DIR / ".build" / "release" / "tandem"


class FixtureHandler(BaseHTTPRequestHandler):
    def log_message(self, _fmt, *_args):
        return

    def _send(self, code: int, body: str, content_type: str = "text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/ok-spa":
            next_data = json.dumps({"props": {"sku": "00427", "authToken": "tok_secret", "name": "Tidepool Mug"}})
            self._send(
                200,
                f"""<!doctype html><html><head><title>Tidepool Mug</title>
                <script id="__NEXT_DATA__" type="application/json">{next_data}</script>
                <script type="application/ld+json">{{"@type":"Product","name":"Tidepool Mug"}}</script>
                </head><body><main><h1>Tidepool Mug</h1>
                <div itemscope itemtype="https://schema.org/Product"><span itemprop="sku">00427</span><span itemprop="price">18.50</span></div>
                <table><tr><th>Field</th><th>Value</th></tr><tr><td>SKU</td><td>00427</td></tr></table>
                <p>Ceramic mug with speckled glaze and comfortable handle for everyday coffee and tea.</p>
                </main></body></html>""",
            )
        elif self.path == "/login-wall":
            self._send(
                200,
                "<!doctype html><html><head><title>Sign in</title></head><body>"
                "<form><input type='email' name='email'><input type='password' name='password'><button>Sign in</button></form>"
                "</body></html>",
            )
        elif self.path == "/challenge":
            self._send(
                200,
                "<!doctype html><html><head><title>Just a moment...</title>"
                "<script src='/cdn-cgi/challenge-platform/scripts/jsd/main.js'></script>"
                "</head><body>Verify you are human</body></html>",
            )
        elif self.path == "/soft-challenge":
            self._send(
                200,
                "<!doctype html><html><head><title>Loading page</title>"
                "<script src='/cdn-cgi/challenge-platform/scripts/jsd/main.js'></script>"
                "</head><body>Checking connection</body></html>",
            )
        elif self.path == "/docs-cloudflare":
            self._send(
                200,
                "<!doctype html><html><head><title>Bot Mitigation Docs</title></head><body><main>"
                "<h1>Understanding Challenge Pages</h1>"
                "<p>This guide explains how browsers render bot verification screens and login forms for automated test suites. "
                "The examples below are quoted strictly inside inert code blocks so documentation is never mistaken for a block.</p>"
                "<pre><code>&lt;title&gt;Just a moment...&lt;/title&gt; /cdn-cgi/challenge-platform/ &lt;input type=\"password\"&gt;</code></pre>"
                "</main></body></html>",
            )
        elif self.path == "/giant":
            items = [{"id": i, "label": ("needle-item" if i == 42 else f"item-{i}"), "pad": "x" * 160} for i in range(360)]
            payload = json.dumps({"meta": {"count": len(items)}, "items": items})
            self._send(200, payload, "application/json")
        else:
            self._send(404, "not found", "text/plain")


class MCPClient:
    def __init__(self, binary: Path, profile: str = "full"):
        env = dict(os.environ)
        env["TANDEM_TELEMETRY"] = "0"
        self.proc = subprocess.Popen(
            [str(binary), "--profile", profile],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self._id = 0

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()

    def request(self, method: str, params: dict | None = None) -> tuple[dict, float]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self._id += 1
        req_id = self._id
        line = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params or {}})
        t0 = time.perf_counter()
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        raw = self.proc.stdout.readline()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        if not raw:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"EOF from Tandem MCP on {method}; stderr={err}")
        try:
            msg = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise AssertionError(f"Stdout JSON-RPC framing corrupted: {raw!r}") from exc
        assert msg.get("id") == req_id, f"ID mismatch: expected {req_id}, got {msg.get('id')}"
        return msg, dt_ms

    def call_tool(self, name: str, arguments: dict | None = None) -> tuple[bool, dict, float]:
        msg, dt_ms = self.request("tools/call", {"name": name, "arguments": arguments or {}})
        assert "result" in msg, f"Expected result object for {name}, got {msg}"
        res = msg["result"]
        is_err = bool(res.get("isError"))
        content = res.get("content") or []
        assert content and content[0].get("type") == "text", f"Missing text block for {name}"
        payload = json.loads(content[0]["text"])
        return is_err, payload, dt_ms

    def close(self):
        if self.proc.poll() is None:
            try:
                if self.proc.stdin:
                    self.proc.stdin.close()
                self.proc.wait(timeout=5)
            except Exception:
                self.proc.kill()
                self.proc.wait(timeout=5)


def percentile(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round((p / 100.0) * (len(s) - 1)))))
    return s[idx]


def run_profile_checks(binary: Path, profile: str, expected_tools: int):
    with MCPClient(binary, profile=profile) as mcp:
        init_msg, _ = mcp.request("initialize", {"protocolVersion": "2024-11-05"})
        instr = init_msg["result"]["instructions"]
        assert "Browser vs native routing" in instr and "JSON.stringify" in instr
        assert len(instr.encode("utf-8")) < 2048
        list_msg, _ = mcp.request("tools/list")
        tools = list_msg["result"]["tools"]
        assert len(tools) == expected_tools, f"profile={profile}: expected {expected_tools} tools, got {len(tools)}"
        is_err, payload, _ = mcp.call_tool("cu_chrome", {"action": "tabs", "expected_url": "example.com"})
        assert is_err and payload.get("error_code") == "INVALID_PARAMS"
        assert payload.get("suggestions", {}).get("expected_url") == "expected_url_contains"


def run_soak_and_downloads(binary: Path):
    latencies: list[float] = []
    with tempfile.TemporaryDirectory(prefix="tandem-soak-", dir="/private/tmp") as td:
        good_csv = Path(td) / "export.csv"
        good_csv.write_text("id,name\n1,Mug\n", encoding="utf-8")
        bad_csv = Path(td) / "interstitial.csv"
        bad_csv.write_text("<!doctype html><html><head><title>Sign in</title></head><body><form><input type='password'></form></body></html>", encoding="utf-8")

        with MCPClient(binary, profile="full") as mcp:
            mcp.request("initialize", {"protocolVersion": "2024-11-05"})

            err, rec, _ = mcp.call_tool("cu_chrome", {"action": "downloads", "path": str(good_csv)})
            assert not err and rec["detected_format"] == "csv" and rec["quarantined"] is False

            err, rec_bad, _ = mcp.call_tool("cu_chrome", {"action": "downloads", "path": str(bad_csv)})
            assert not err and rec_bad["quarantined"] is True and rec_bad["page_status"] == "login_wall"

            # 50-call sustained stdio soak mixing healthy calls + recoverable invalid-arg errors
            for i in range(50):
                mod = i % 5
                if mod == 0:
                    err, p, dt = mcp.call_tool("cu_status", {})
                    assert not err and p.get("ok") is True
                elif mod == 1:
                    err, p, dt = mcp.call_tool("cu_apps", {"action": "list"})
                    assert not err and p.get("ok") is True
                elif mod == 2:
                    err, p, dt = mcp.call_tool("cu_script", {"code": f"globalThis.soak = {i}; return {i} * 2;"})
                    assert not err and p.get("result") == i * 2
                elif mod == 3:
                    err, p, dt = mcp.call_tool("cu_system", {"action": "volume_get", "dry_run": True})
                    assert not err and p.get("ok") is True
                else:
                    err, p, dt = mcp.call_tool("cu_chrome", {"action": "tabs", "bogus_typo": i})
                    assert err and p.get("error_code") == "INVALID_PARAMS"
                latencies.append(dt)

            err, rel, _ = mcp.call_tool("cu_release", {"close_chrome": False})
            assert not err and rel.get("ok") is True

    p50 = percentile(latencies, 50)
    p95 = percentile(latencies, 95)
    print(f"SOAK_PASS calls={len(latencies)} p50={p50:.2f}ms p95={p95:.2f}ms mean={statistics.mean(latencies):.2f}ms")


def run_live_headless_checks(binary: Path):
    chrome_bin = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if not chrome_bin.exists():
        print("HEADLESS_SKIP reason=chrome_binary_missing")
        return

    server = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{port}"
    try:
        with MCPClient(binary, profile="full") as mcp:
            mcp.request("initialize", {"protocolVersion": "2024-11-05"})

            # Structured extraction + secret scrubbing + ok status
            err, spa, _ = mcp.call_tool("cu_chrome", {
                "action": "headless_scrape",
                "url": f"{base}/ok-spa",
                "structured": True,
                "capture_network": False,
                "timeout_ms": 5000,
            })
            assert not err and spa.get("ok") is True, f"ok-spa failed: {spa}"
            res = spa["result"]
            assert res["page_status"] == "ok", f"unexpected ok-spa status: {res}"
            next_props = res["hydration_state"]["__NEXT_DATA__"]["props"]
            assert next_props["sku"] == "00427" and "authToken" not in next_props
            assert res["microdata"][0]["props"]["sku"] == "00427"
            assert len(res["tables"]) == 1

            # Title-level challenge gate (existing NEEDS_HUMAN hard stop)
            err, chal, _ = mcp.call_tool("cu_chrome", {
                "action": "headless_scrape",
                "url": f"{base}/challenge",
                "capture_network": False,
                "timeout_ms": 4000,
            })
            assert err and chal.get("error_code") == "NEEDS_HUMAN", f"/challenge: expected NEEDS_HUMAN, got {chal}"

            # Soft-block DOM classifications (bypass title gate)
            for path, want in [
                ("/login-wall", "login_wall"),
                ("/soft-challenge", "challenge"),
                ("/docs-cloudflare", "ok"),
            ]:
                err, out, _ = mcp.call_tool("cu_chrome", {
                    "action": "headless_scrape",
                    "url": f"{base}{path}",
                    "capture_network": False,
                    "timeout_ms": 4000,
                })
                assert not err and out["result"]["page_status"] == want, f"{path}: expected {want}, got {out}"

            # Oversized JSON spill -> seek via read_spill + json_pointer
            err, giant, _ = mcp.call_tool("cu_chrome", {
                "action": "headless_scrape",
                "url": f"{base}/giant",
                "js": "document.body.innerText",
                "capture_network": False,
                "timeout_ms": 4000,
            })
            assert not err and giant.get("truncated") is True and giant.get("spill_id"), f"giant did not spill: {giant.keys()}"
            err, sp_rows, _ = mcp.call_tool("cu_chrome", {
                "action": "read_spill",
                "spill_id": giant["spill_id"],
                "json_pointer": "/items",
                "contains": "needle-item",
            })
            assert not err and sp_rows.get("sha256_verified") is True and sp_rows.get("total_rows") == 1, f"read_spill failed: {sp_rows}"
            assert sp_rows["rows"][0]["id"] == 42

            mcp.call_tool("cu_release", {"close_chrome": False})
    finally:
        server.shutdown()
        server.server_close()

    # Verify zero leaked tandem-headless Chrome processes
    pg = subprocess.run(["pgrep", "-fl", "tandem-headless-"], capture_output=True, text=True)
    leaked = pg.stdout.strip()
    assert not leaked, f"Orphan headless Chrome leaked:\n{leaked}"
    print("HEADLESS_PASS ok-spa/login-wall/challenge-needs-human/soft-challenge/docs-cloudflare/giant-spill orphan_count=0")


def main() -> int:
    parser = argparse.ArgumentParser(description="Tandem stdio-MCP soak and recovery harness")
    parser.add_argument("--binary", type=Path, default=DEFAULT_BIN)
    parser.add_argument("--no-headless", action="store_true")
    args = parser.parse_args()

    if not args.binary.exists():
        print(f"ERROR: binary not found at {args.binary}", file=sys.stderr)
        return 1

    run_profile_checks(args.binary, "full", 16)
    run_profile_checks(args.binary, "minimal", 4)
    print("PROFILES_PASS full=16 minimal=4")
    run_soak_and_downloads(args.binary)
    if not args.no_headless:
        run_live_headless_checks(args.binary)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
_tmp_dir = tempfile.TemporaryDirectory(prefix="tdm-parity-")
scratch = Path(_tmp_dir.name)
bin_path = root / "scratch" / "build" / "debug" / "tandem"
if not bin_path.exists():
    bin_path = root / ".build" / "release" / "tandem"
if not bin_path.exists():
    print(f"ERROR: tandem binary not found under {root} (run `make build` first).", file=sys.stderr)
    sys.exit(1)
scratch.mkdir(parents=True, exist_ok=True)
home = scratch / "home"
home.mkdir(parents=True, exist_ok=True)

now = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
ev_path = scratch / "events.jsonl"
# Use a fixed timestamp within 24h of real wall clock so CLI `insights` includes it
from datetime import timedelta
ts_now = datetime.now(timezone.utc)
ts_1 = (ts_now - timedelta(minutes=5)).isoformat().replace("+00:00", "Z")
ts_2 = (ts_now - timedelta(minutes=5) + timedelta(milliseconds=200)).isoformat().replace("+00:00", "Z")
ts_3 = (ts_now - timedelta(minutes=5) + timedelta(milliseconds=500)).isoformat().replace("+00:00", "Z")
ts_4 = (ts_now - timedelta(minutes=5) + timedelta(milliseconds=900)).isoformat().replace("+00:00", "Z")

rows = [
    # 1. Failed nested script call -> both credit +210 tok and +3.0s despite ok=False!
    {"schema": "tandem-event-v1", "event": "tool_call", "ts": ts_1, "version": "3.4.0", "session_id": "s1", "distinct_id": "claude",
     "properties": {"tool": "cu_chrome", "tool_action": "cu_chrome.eval", "ok": False, "timing_ms": 100, "response_bytes": 200, "in_script": True, "seq": 1, "gap_is_idle": True}},
    # 2. Legacy v3.4.0 nested call (no in_script, no gap_is_idle) inside cu_script below
    {"schema": "tandem-event-v1", "event": "tool_call", "ts": ts_2, "version": "3.4.0", "session_id": "s1", "distinct_id": "claude",
     "properties": {"tool": "cu_chrome", "tool_action": "cu_chrome.eval", "ok": True, "timing_ms": 150, "response_bytes": 400, "seq": 2}},
    # 3. Enclosing cu_script call (covers ts_2 via overlap)
    {"schema": "tandem-event-v1", "event": "tool_call", "ts": ts_3, "version": "3.4.0", "session_id": "s1", "distinct_id": "claude",
     "properties": {"tool": "cu_script", "tool_action": "cu_script", "ok": True, "timing_ms": 400, "response_bytes": 2, "seq": 3, "gap_is_idle": True}},
    # 4. Normal top-level call with response_bytes=2 (0.5 tokens: Swift rounds to 1, Python rounds to 0)
    {"schema": "tandem-event-v1", "event": "tool_call", "ts": ts_4, "version": "3.4.0", "session_id": "s1", "distinct_id": "claude",
     "properties": {"tool": "cu_click", "tool_action": "cu_click", "ok": True, "timing_ms": 50, "response_bytes": 2, "seq": 4, "gap_is_idle": True}},
]
ev_path.write_text("".join(json.dumps(r) + "\n" for r in rows), encoding="utf-8")

env = os.environ.copy()
env["HOME"] = str(home)
env["TANDEM_TELEMETRY_PATH"] = str(ev_path)
env["TANDEM_AUTO_REAP"] = "0"

swift_out = subprocess.check_output([str(bin_path), "--cli", "insights", "--json", "--events", str(ev_path)], env=env, text=True)
swift_d = json.loads(swift_out)

sys.path.insert(0, str(root / "scripts"))
import tandem_hog
py_evs = [json.loads(l) for l in ev_path.read_text().splitlines() if l.strip()]
for e in py_evs:
    e["source"] = "native_telemetry"
py_d = tandem_hog.analyze_events(py_evs)

print("=== SWIFT kpis ===", json.dumps({k: swift_d["kpis"].get(k) for k in ("total_calls", "nested_script_calls", "ok_rate_pct", "p50_ms", "p90_ms")}))
print("=== PY    kpis ===", json.dumps({k: py_d["kpis"].get(k) for k in ("total_calls", "nested_script_calls", "ok_rate_pct", "p50_ms", "p90_ms")}))
print("=== SWIFT net_savings.day ===", json.dumps(swift_d["net_savings"]["day"]))
print("=== PY    net_savings.day ===", json.dumps(py_d["net_savings"]["day"]))
print("=== SWIFT by_client ===", json.dumps(swift_d["by_client"]))
print("=== PY    by_client ===", json.dumps(py_d["by_client"]))
print("parse_since_seconds(infh): swift_rc=", subprocess.run([str(bin_path), "--cli", "insights", "--since", "infh", "--events", str(ev_path)], env=env, capture_output=True).returncode,
      "py_val=", tandem_hog.parse_since_seconds("infh"))

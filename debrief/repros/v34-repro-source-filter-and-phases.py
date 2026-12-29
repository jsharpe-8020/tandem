#!/usr/bin/env python3
"""Repro 4: uploadFile candidate selector_hint quoting, dashboard f-source filter, and tandem-tests baseline."""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/private/tmp/tandem-v34-review-scratch")
work = repo / "repros" / "tmp_repro4"
if work.exists():
    shutil.rmtree(work)
work.mkdir(parents=True)

# 1. Verify uploadFile candidate scanner selector_hint on aria-label/data-testid containing quotes and null getAttribute
cb = (repo / "Sources/TandemCore/ChromeBridge.swift").read_text()
m = re.search(r"const addCand = \(el\) => \{.*?\n\s*\};", cb, re.S)
assert m, "addCand not found"
add_cand_js = m.group(0).replace("\\\\", "\\")
test_js = f"""
var candidates = [];
var matchRe = /upload|attach|choose file|browse|resume|cv|drop|drag/i;
var seen = new Set();
{add_cand_js}
var quoted = {{
  tagName: 'BUTTON', id: '', name: '', innerText: 'Upload resume', textContent: '', title: '',
  getAttribute: function(k) {{
    if (k === 'data-testid') return 'upload-"primary"';
    if (k === 'aria-label') return null;
    return null;
  }}
}};
var noGetAttr = {{
  tagName: 'BUTTON', id: '', name: '', innerText: 'Upload', textContent: '', title: '',
  getAttribute: undefined
}};
var errMsg = '';
try {{ addCand(quoted); }} catch (e) {{ errMsg += 'quoted:' + e; }}
try {{ addCand(noGetAttr); }} catch (e) {{ errMsg += 'noGetAttr:' + e; }}
JSON.stringify({{ candidates: candidates, err: errMsg }});
"""
r = subprocess.run(["osascript", "-l", "JavaScript", "-e", test_js], capture_output=True, text=True)
print("UPLOAD_CAND_TEST:", r.stdout.strip(), r.stderr.strip())

# 2. Check dashboard f-source filter with mixed native + backfill events on the same tool_action
fake_home = work / "home"
(fake_home / ".local/share/tandem/telemetry").mkdir(parents=True)
native_path = fake_home / ".local/share/tandem/telemetry/events.jsonl"
bf_path = fake_home / ".local/share/tandem/telemetry/backfill_transcripts.jsonl"
native_path.write_text(json.dumps({
    "schema": "tandem-event-v1", "event": "tool_call", "ts": "2026-12-29T12:00:00Z", "version": "3.4.0",
    "session_id": "n1", "properties": {"tool": "cu_chrome", "action": "eval", "tool_action": "cu_chrome.eval", "ok": True, "timing_ms": 10.0, "queue_wait_ms": 0.0, "response_bytes": 50}
}) + "\n")
bf_path.write_text("\n".join([
    json.dumps({
        "schema": "tandem-event-v1", "event": "tool_call", "ts": "2026-12-28T12:00:00Z", "version": "3.3",
        "session_id": "b1", "properties": {"tool": "cu_chrome", "action": "eval", "tool_action": "cu_chrome.eval", "ok": False, "timing_ms": 900.0, "has_internal_timing": True, "queue_wait_ms": 0.0, "response_bytes": 500}
    }),
    json.dumps({
        "schema": "tandem-event-v1", "event": "tool_call", "ts": "2026-12-28T12:00:05Z", "version": "3.3",
        "session_id": "b1", "properties": {"tool": "cu_chrome", "action": "eval", "tool_action": "cu_chrome.eval", "ok": True, "timing_ms": 800.0, "has_internal_timing": True, "queue_wait_ms": 0.0, "response_bytes": 500}
    }),
]) + "\n")
env = {**os.environ, "HOME": str(fake_home), "TANDEM_TELEMETRY_PATH": str(native_path)}
r2 = subprocess.run([sys.executable, str(repo / "scripts/tandem_hog.py"), "--no-sync", "--json"], env=env, capture_output=True, text=True)
digest = json.loads(r2.stdout)
print("DASH_ACTION_ROW:", json.dumps(digest["actions"][0]))
# Inspect dashboard.html renderInsights JS filter logic in real dashboard.html
dash_html = (fake_home / ".local/share/tandem/dashboard.html").read_text()
m_f = re.search(r"function renderInsights\(\)\{.*?\n\}", dash_html, re.S)
print("DASH_FILTER_USES_COMBINED_COUNTS:", "r.sources[src]" in (m_f.group(0) if m_f else "") and "by_source" not in (m_f.group(0) if m_f else ""))

# 3. Verify Session.swift handleChrome expect allowlist & osa_exec coverage & audit timing_ms
sess = (repo / "Sources/TandemCore/Session.swift").read_text()
m_exp = re.search(r'if let expectSpec, (\[[^\]]+\])\.contains\(action\)', sess)
print("EXPECT_ALLOWLIST:", m_exp.group(1) if m_exp else "MISSING")
print("FILL_FIELDS_IN_EXPECT_ALLOWLIST:", "fill_fields" in (m_exp.group(1) if m_exp else ""))
print("OSA_EXEC_RECORD_COUNT_IN_SESSION:", sess.count('timer?.record("osa_exec"'))
print("AUDIT_TIMING_MS_COUNT_IN_SESSION:", sess.count('"timing_ms"'))

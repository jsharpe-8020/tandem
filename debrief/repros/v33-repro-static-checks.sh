#!/usr/bin/env bash
set -euo pipefail
REPO="${1:?usage: bash repro_static_checks.sh <repo-root>}"

echo "=== CHECK 1: SessionJournal.exportTrajectory vs real journal schema ==="
grep -n 'append(type:' "$REPO/Sources/AgyCUCore/SessionJournal.swift" | head -n 5
grep -n 'obj\["event"\]\|case "tool_end"' "$REPO/Sources/AgyCUCore/SessionJournal.swift"
if [ -x "$REPO/.build/release/agy-cu" ]; then
  TMPJ="$(mktemp /tmp/agy-cu-real-journal.XXXXXX.jsonl)"
  trap 'rm -f "$TMPJ"' EXIT
  cat > "$TMPJ" <<'EOF'
{"seq":1,"parent_seq":0,"ts":"2026-12-26T17:00:00.000Z","type":"session_start","pid":4242,"session_id":"real1"}
{"seq":2,"parent_seq":1,"ts":"2026-12-26T17:00:01.000Z","type":"tab_opened","pid":4242,"session_id":"real1","tab_id":77,"initial_url":"https://example.com"}
{"seq":3,"parent_seq":2,"ts":"2026-12-26T17:00:02.000Z","type":"step_intent","pid":4242,"session_id":"real1","tool":"cu_chrome","target":"navigate"}
{"seq":4,"parent_seq":3,"ts":"2026-12-26T17:00:02.050Z","type":"step_committed","pid":4242,"session_id":"real1","intent_seq":3,"tool":"cu_chrome","timing_ms":50.0}
{"seq":5,"parent_seq":4,"ts":"2026-12-26T17:00:03.000Z","type":"tool_call","pid":4242,"session_id":"real1","tool":"cu_click","ok":false,"timing_ms":12.0,"error_code":"STALE_REF"}
{"seq":6,"parent_seq":5,"ts":"2026-12-26T17:00:04.000Z","type":"tab_closed","pid":4242,"session_id":"real1","tab_id":77}
EOF
  "$REPO/.build/release/agy-cu" --cli export-trajectory "$TMPJ"
fi

echo "=== CHECK 2: confirm_token missing from cu_scope and cu_file_pick MCP schemas ==="
python3 - "$REPO/Sources/AgyCUCore/MCPProtocol.swift" <<'PY'
import sys, re
src = open(sys.argv[1]).read()
for name in ["cu_scope", "cu_file_pick", "cu_chrome"]:
    m = re.search(rf'"name": "{name}".*?\n            \]', src, re.S)
    print(f"{name} schema has confirm_token:", bool(m and '"confirm_token"' in m.group(0)))
PY

echo "=== CHECK 3: handleScope silent fallback on unknown chrome_tab_id ==="
sed -n '1245,1275p' "$REPO/Sources/AgyCUCore/Session.swift"

echo "=== CHECK 4: MODAL_SHEET_OPEN picks arbitrary .first window ==="
sed -n '3500,3512p' "$REPO/Sources/AgyCUCore/Session.swift"

echo "=== CHECK 5: leaseTable acquire skipped when tabId==nil and release/journal missing in close_after ==="
sed -n '3549,3556p' "$REPO/Sources/AgyCUCore/Session.swift"
sed -n '3955,3972p' "$REPO/Sources/AgyCUCore/Session.swift"

echo "=== CHECK 6: OutputGuard regex gap on 'ignore the/your previous instructions' ==="
grep -n 'ignore_previous_instructions' "$REPO/Sources/AgyCUCore/OutputGuard.swift"

echo "=== CHECK 7: Taint scan misses value/href/title in dom_snapshot and title/h1/headings/links in extract_page ==="
sed -n '3688,3714p' "$REPO/Sources/AgyCUCore/Session.swift"

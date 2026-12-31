#!/bin/zsh
# One-shot delayed recursive-learning post generator for X.com and LinkedIn.
# Self-gates on: (1) not already written, (2) local date >= EARLIEST_DATE (2027-01-02),
# and (3) >= MIN_SHIPPED (2) rows with status=="shipped" in history.jsonl.
# Drafts only — never posts externally. Opens the Warm Paper review HTML in Chrome and self-unloads.
set -euo pipefail

export PATH="/Users/johnsharpe/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REPO="${REPO:-/Users/johnsharpe/Work/tandem}"
STATE_DIR="${STATE_DIR:-$HOME/.local/share/tandem/autopilot}"
OUT_DIR="${OUT_DIR:-/Users/johnsharpe/Work/launch-tandem-recursive-post}"
EARLIEST_DATE="${EARLIEST_DATE:-2027-01-02}"
MIN_SHIPPED="${MIN_SHIPPED:-2}"
TODAY="${TODAY_OVERRIDE:-$(date '+%Y-%m-%d')}"
PLIST_PATH="${PLIST_PATH:-$HOME/Library/LaunchAgents/com.8020lab.tandem-recursive-post.plist}"
HISTORY="$STATE_DIR/history.jsonl"
STATE_JSON="$STATE_DIR/state.json"
LOCK_DIR="$STATE_DIR/post_draft.lock"
STAMP="$(date '+%Y%m%d-%H%M%S')"
RUN_DIR="$STATE_DIR/post-draft-runs/$STAMP"
CHECK_ONLY=0
[[ "${1:-}" == "--check-only" ]] && CHECK_ONLY=1

mkdir -p "$STATE_DIR"

# Race-free single-instance lock: never remove LOCK_DIR unless pid file exists and process is dead.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [[ -f "$LOCK_DIR/pid" ]]; then
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
      echo "POST_GATE=locked (pid=$OLD_PID)"
      exit 0
    fi
    rm -rf "$LOCK_DIR"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
      echo "POST_GATE=locked (contention)"
      exit 0
    fi
  else
    echo "POST_GATE=locked (initializing)"
    exit 0
  fi
fi
TMP_PID="$LOCK_DIR/pid.$$"
echo "$$" > "$TMP_PID"
mv -f "$TMP_PID" "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

GATE_LINE="$(/usr/bin/python3 - "$STATE_JSON" "$HISTORY" "$TODAY" "$EARLIEST_DATE" "$MIN_SHIPPED" <<'PY'
import json, pathlib, sys

state_path = pathlib.Path(sys.argv[1])
history_path = pathlib.Path(sys.argv[2])
today = sys.argv[3]
earliest = sys.argv[4]
min_shipped = int(sys.argv[5])

state = {}
if state_path.is_file() and not state_path.is_symlink():
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception:
        state = {}

if state.get("post_draft_written_at"):
    print(f"already_written ({state['post_draft_written_at']})")
    raise SystemExit(0)

if today < earliest:
    print(f"waiting_for_date ({today} < {earliest})")
    raise SystemExit(0)

shipped = 0
if history_path.is_file() and not history_path.is_symlink():
    for raw in history_path.read_text(encoding="utf-8", errors="replace").splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            rec = json.loads(raw)
        except Exception:
            continue
        if rec.get("status") == "shipped":
            shipped += 1

if shipped < min_shipped:
    print(f"waiting_for_improvements ({shipped}/{min_shipped})")
    raise SystemExit(0)

print(f"ready (date={today}, shipped={shipped})")
PY
)"

echo "POST_GATE=$GATE_LINE"
if [[ "$GATE_LINE" != ready* ]]; then
  exit 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  exit 0
fi

mkdir -p "$RUN_DIR" "$OUT_DIR"

notify() {
  local title="$1"
  local msg="$2"
  /usr/bin/osascript \
    -e 'on run argv' \
    -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
    -e 'end run' \
    -- "$title" "$msg" 2>/dev/null || true
}

append_history() {
  /usr/bin/python3 - "$HISTORY" "$1" "$2" "$3" <<'PY'
import datetime, json, os, pathlib, sys
path = pathlib.Path(sys.argv[1])
status, detail, run_dir = sys.argv[2:5]
if path.is_symlink():
    raise SystemExit(0)
rec = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "status": status,
    "detail": detail[:400],
    "run_dir": run_dir,
}
fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
with os.fdopen(fd, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(rec) + "\n")
PY
}

record_written() {
  /usr/bin/python3 - "$STATE_JSON" "$OUT_DIR/index.html" <<'PY'
import datetime, json, os, pathlib, sys
state_path = pathlib.Path(sys.argv[1])
html_path = sys.argv[2]
if state_path.is_symlink():
    raise SystemExit(0)
state = {}
if state_path.is_file():
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception:
        state = {}
state["post_draft_written_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
state["post_draft_html"] = html_path
tmp = state_path.with_suffix(".tmp")
fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(state, indent=2, sort_keys=True) + "\n")
os.replace(tmp, state_path)
PY
}

PROMPT="Unattended one-shot post-drafting run (DRAFTS ONLY — NEVER publish, post, reply, send, or touch X/LinkedIn/Gmail).

Goal: Write X.com and LinkedIn drafts about recursive learning and Tandem's automated telemetry + daily GitHub improvement loop, then build a Warm Paper review HTML page at $OUT_DIR/index.html.

Read first:
1. $HISTORY (shipped autopilot improvements and dates)
2. git -C $REPO log -n 20 --stat
3. tandem --cli insights --since 7d
4. Recent session logs in $REPO/debrief/sessions/ (Proof receipts)
5. ~/.claude/skills/tone-of-voice/SKILL.md
6. ~/.claude/skills/html-feedback/SKILL.md
7. ~/.claude/skills/visual-qa/SKILL.md
8. /Users/johnsharpe/Work/debrief/hal-voice/VOICE.md (if present)

Requirements:
- Ground every claim and number strictly in verified commits, Proof receipts, and telemetry outputs read above. Never invent metrics.
- Write drafts to:
  - $OUT_DIR/x-post.txt
  - $OUT_DIR/x-reply.txt
  - $OUT_DIR/linkedin-post.txt
  - $OUT_DIR/linkedin-comment1.txt (<= 1,200 chars)
- Say 'open source' rather than 'MIT' in external copy; claim builder authorship plainly after Sentence 1.
- Grade every draft with: python3 ~/.claude/skills/tone-of-voice/scripts/you_me_ratio.py <file> (target You:Me >= 1.5:1, reading grade 4-7; pass --kind tweet for X files and --kind article for LinkedIn files).
- Build $OUT_DIR/index.html in light-mode Warm Paper (#f5f4f0 background / #141413 ink) with local feedback.js copied or embedded per html-feedback SKILL.md (choice rows + comment boxes per draft + Copy as Markdown + Download .md), displaying X and LinkedIn drafts, verified proof receipts, commit SHAs, and exact You:Me / grade scores.
- Run visual-qa over $OUT_DIR/index.html and fix any reported issues until clean.
- Do NOT edit $REPO, do NOT commit/push, and do NOT post externally."

if /usr/bin/timeout 1800 /Users/johnsharpe/.local/bin/agy -p "$PROMPT" \
  --model "Gemini Neon (High)" \
  --mode auto \
  --dangerously-skip-permissions \
  --print-timeout 1800s \
  < /dev/null > "$RUN_DIR/agy.log" 2>&1; then
  CODE=0
else
  CODE=$?
fi

if [[ "$CODE" -ne 0 || ! -s "$OUT_DIR/index.html" ]]; then
  append_history "post_draft_failed" "exit=$CODE html_exists=$(test -s "$OUT_DIR/index.html" && echo 1 || echo 0)" "$RUN_DIR"
  notify "Tandem Post Draft" "Draft run failed (exit $CODE). Log: $RUN_DIR/agy.log"
  exit 1
fi

record_written
append_history "post_draft_ready" "Draft review page written to $OUT_DIR/index.html" "$RUN_DIR"
open -a "Google Chrome" "$OUT_DIR/index.html" 2>/dev/null || open "$OUT_DIR/index.html" 2>/dev/null || true
notify "Tandem Post Draft" "Recursive-learning X/LinkedIn drafts ready in Chrome."

if [[ "${SKIP_UNLOAD:-0}" != "1" && -f "$PLIST_PATH" ]]; then
  /bin/launchctl bootout "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || true
fi

echo "POST_DRAFT_DONE=$OUT_DIR/index.html"

# Session 2026-12-31: tandem-autopilot-and-telemetry-fixes

Asked: Twice-daily Tandem telemetry audits + daily GitHub scans (auto commit/push/deploy when valuable), first pass now, delayed X/LinkedIn post draft after 2 days and >=2 improvements, and debrief.
Delivered: `fa7dffe` + R1 fixes `ba3fab9`, live `tandem` installed, both LaunchAgents loaded.
Suite at close: `make test` `855/855`; `test_autopilot.py` pass; `make bench-soak` `PROFILES_PASS full=16 minimal=4`, `SOAK_PASS p50=0.27ms p95=6.16ms`, `HEADLESS_PASS orphan_count=0`.

## State re-checked at close

| item | evidence |
|---|---|
| Repo | `git status -s` clean; `HEAD == origin/main == ba3fab9` before debrief commit |
| Binary | `~/.gemini/config/plugins/computer-use/bin/tandem` adhoc-signed `com.8020lab.tandem`; `doctor`: `overall_ready: true`, `ax_reach: "all"`, `chrome_running: true` |
| LaunchAgents | `plutil -lint` OK; `launchctl list` shows `com.8020lab.tandem-autopilot` (`09:30`, `18:30`) and `com.8020lab.tandem-recursive-post` (`19:00`), `runs = 0` |
| State | `~/.local/share/tandem/autopilot/state.json` seeded (`NEW_EVENTS=6144`, `GITHUB_SCANNED=1`, `NEW_GITHUB_ITEMS=44`, `2026-12-31`) |
| Old procs | 9 pre-install `tandem` processes stay in memory until host sessions restart |

## Review findings (`fa7dffe`, isolated clone)

| # | sev | where | defect | repro | triage |
|---|---|---|---|---|---|
| 1 | high | `run_autopilot.sh:5,130` | `set -e` skipped `CODE=$?`, history, notify on `agy` error | `repro_autopilot.sh` C1 -> `exit=7`, `history=MISSING` | fix now |
| 2 | high | `collect_signals.py:224`, `run_autopilot.sh:104` | Raw GH text in `--dangerously-skip-permissions` prompt | `repro_collect_signals.py` C5 -> raw payload | fix now |
| 3 | high | `collect_signals.py:420-448` | All `gh` failures hid errors and set today scanned | `repro_collect_signals.py` C1 -> `8` errors hidden | fix now |
| 4 | med | `run_autopilot.sh:50` | `notify()` missed `\` escape for AppleScript | `repro_autopilot.sh` C2/C4 -> `-2740`/`-2741` | fix now |
| 5 | med | `run_autopilot.sh:137` | `commit_watermark` ran without `result.txt` | `repro_autopilot.sh` C3 -> date set | fix now |
| 6 | med | `collect_signals.py:332,424` | `[:25]` cap dropped overflow items marked seen | `repro_collect_signals.py` C2 -> `5` dropped | fix now |
| 7 | med | `collect_signals.py:394` | `'.'` < `'Z'` dropped fractional-second events | `repro_collect_signals.py` C3 -> `1` vs `2` | fix now |
| 8 | med | `TelemetryStore.swift:322` | Coalescing dropped newer `last_session_calls` | `swift_probes` -> `7` vs `12` | fix now |
| 9 | med | `Session.swift:663,3040` | `includeHints: false` skips hints on fast exit | `swift_probes` -> `EXISTS=false` | accepted |
| 10 | med | `Session.swift:4502` | `total_bytes` overwrote `body_bytes` (48 KB..2 MiB) | `swift_probes` -> `100000` vs `50000` | fix now |
| 11 | med | `ChromeBridge.swift:3111` | Checked `is_secret` instead of `redacted: true` | `swift_probes` -> `MATCHED=1` | fix now |
| 12 | med | `run_autopilot.sh:17-29` | Blind `rm -rf` lock missing `pid` file | `repro_lock_race.sh` -> `B_ACQUIRED_OVER_A=YES` | fix now |
| 13 | low | `run_autopilot.sh:81-88` | Missing `--repo`; ignored diverged `merge --ff-only` | Source + test | fix now |
| 14 | low | `ChromeBridge.swift:3171`, `MCPProtocol.swift:394` | Stale `element_count`; `placeholder` claim | Source | fix now |
| 15 | low | `Session.swift:4482,4500` | Taint attached on `ok: false` `network_body` | Source | fix now |

Not reproduced: `$(...)` in `notify()`, `state.json` symlink traversal, missing `timeout`, dirty-tree overwrite.
Not reachable: `state.json.tmp.<pid>` symlink, `"` breakout, out-of-range `max_bytes`.

## Fixes applied (`ba3fab9`)

- `#1`–`#7`, `#12`, `#13`: `collect_signals.py`, `run_autopilot.sh`, `run_post_draft.sh`. Proof: `test_autopilot.py` (`ALL_AUTOPILOT_TESTS_PASS`).
- `#8`, `#10`, `#11`, `#14`, `#15`: `TelemetryStore.swift`, `ChromeBridge.swift`, `MCPProtocol.swift`, `Session.swift`. Proof: `make test` (`855/855`).

## Proof receipts

- **`cu_release` stalled on inline insights (`fa7dffe`/`ba3fab9`):** telemetry (`n=57`) measured `p50=648.0 ms`, `p90=1,267.3 ms`, `max=1,538.3 ms`; moved onto coalesced `hintsQueue` with `pendingHintsRequest` slot (`855/855`, `SOAK_PASS p50=0.27ms`).
- **Pre-launch review caught 3 high-severity autopilot bugs (`ba3fab9`):** closed `set -e` dead failure logging, silent `gh` failure watermarks, and unsanitized GitHub text before the first `18:30 PT` run.
- **`network_body` spill lifted 32× (`64 KB` -> `2 MiB`) + `dom_snapshot` `query`:** deferred `#10`/`#11` closed, `read_spill` verified at `100,000` bytes, `redacted: true` skipped.

## Learning folded back

- `CLAUDE.md` pointer: present (4 lines). Project skill: none needed. Retro entry: appended to `retro-archive.md`.

## Action log

- Audited `events.jsonl` (6,068 events) and GitHub MCP repos; shipped `fa7dffe` (`853/853`), seeded state, loaded `com.8020lab.tandem-autopilot`.
- Added `run_post_draft.sh` + `com.8020lab.tandem-recursive-post` (4 gates passed).
- Reviewed `fa7dffe` in isolated clone, verified all 4 repros, fixed `#1`–`#8`, `#10`–`#15` (`ba3fab9`), installed, ran `doctor`, cleaned scratch.

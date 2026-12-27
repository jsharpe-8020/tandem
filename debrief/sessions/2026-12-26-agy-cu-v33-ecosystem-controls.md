# Session 2026-12-26: agy-cu-v33-ecosystem-controls

Asked: Review top computer-use GitHub repos for lessons benefiting `agy-cu`, implement the high-ROI ideas (`v3.3.0`), then run `/session-debrief`.
Delivered: Shipped `agy-cu` v3.3.0 (`8c592b6`) + Step-2 hardening (`28c9839`) across browser grounding, WebMCP, prompt-injection hygiene/taint escalation, zero-ML SoM/`zoom_ref`/`ax_sparse`, unified Chrome-desktop seam/tab leases, `CDPNetworkTracker`, and `--cli doctor`/`export-trajectory`, installed locally (`main` unpushed above `f6e73f8`).
Test suite at close: `make test` -> `SUMMARY: 621/621 passed, 0 failed` (zero Swift compiler warnings); `node benchmarks/bench_v3.mjs` -> `16`/`4` tools, `86.3%` schema cut, `1.65x` warm OSA speedup.

## State re-checked at close

| item | evidence |
|---|---|
| Installed binary version & TCC | `~/.gemini/config/plugins/computer-use/bin/agy-cu --cli status` -> `ok: true, version: "3.3.0", ax: true, ax_reach: "all", screen_recording: true, tier: "ax+vision+capture"` |
| `--cli doctor` readiness | `--cli doctor` -> exit `0`, `overall_ready: true, input_monitoring: true, chrome_running: true, chrome_cdp_reachable: false` |
| Hygiene | `pgrep -fl "grip-helper"` -> `none`; `~/.cache/agy-cu/approvals.json` -> `absent` |

## Review findings

Isolated clone `/tmp/agy-cu-review-v33` reviewed at `8c592b6` by fresh subagent `062391d9-0217-4211-b4c9-71c81f33e627`. All 10 findings independently reproduced verbatim before patching.

| # | severity | where | defect | trigger (reach) | repro | triage |
|---|---|---|---|---|---|---|
| 1 | High | `SessionJournal.swift:500,508` | `exportTrajectory` read `"event":"tool_end"` instead of real `"type"` schema | real `SessionJournal` JSONL (normal use) | `v33-repro-static-checks.sh` CHECK 1 -> `steps:[]` | fix now |
| 2 | High | `ChromeBridge.swift:2148` | `elementsFromPoint` retargeted Shadow DOM hits to host, dropping buttons | open Shadow DOM / iframe (normal use) | `v33-repro-js-bypasses.sh` -> `occluded_count:1` | fix now |
| 3 | High | `ChromeBridge.swift:2819` | `extractPageScript` bypassed by 6 CSS/DOM hiding traps + hidden `h1` | hostile webpage (misuse) | `v33-repro-js-bypasses.sh` -> `hidden_nodes_stripped:0` | fix now |
| 4 | High | `ChromeBridge.swift:2023` | `domHashHelperJS` omitted `[onclick]`, `[tabindex]`, `cursor:pointer` | custom clickable swap (misuse) | `v33-repro-js-bypasses.sh` -> `identical:true` | fix now |
| 5 | Medium | `Session.swift:1245` | `cu_scope(chrome_tab_id:)` fell back to frontmost Chrome window on miss | stale/unknown `chrome_tab_id` (normal use) | `v33-repro-static-checks.sh` CHECK 3 | fix now |
| 6 | Medium | `MCPProtocol.swift:133,404` | `cu_scope`/`cu_file_pick` omitted `confirm_token` from `inputSchema` | strict MCP client after taint (normal use) | `v33-repro-static-checks.sh` CHECK 2 -> `False` | fix now |
| 7 | Medium | `Session.swift:3551,3958` | Tab lease skipped `window_index`/`tab_index`; `close_after` leaked lease & journal close | parallel daemon clients (normal use) | `v33-repro-static-checks.sh` CHECK 5 | fix now |
| 8 | Medium | `Session.swift:3690` / `OutputGuard.swift:109` | Taint scan skipped `title`/`value`/`href`/`h1`/`headings`/`links`; regex missed `the`/`your`/`forget` | hidden injection phrasing (misuse) | `v33-repro-static-checks.sh` CHECK 6/7 | fix now |
| 9 | Medium | `ChromeBridge.swift:2430` / `Session.swift:3504` | `type_index`/`click_index` ignored `disabled`/`readOnly`; `MODAL_SHEET_OPEN` picked `.first` | disabled input / 2+ Chrome windows (normal use) | `v33-repro-js-bypasses.sh` -> `ok:true` | fix now |
| 10 | Low | `README.md:105` | Stale test count `579/579` | reading README (normal use) | `grep 579/579 README.md` | fix now |

Not reproduced: empty/corrupt journal crash; SoM pixel leak over secret rect; `zoom_ref` negative-coord crash. Not reachable: JS string breakout (all via `jsStringLiteral`).

## Fixes applied

- #1–#10 fixed in `28c9839` with regression tests `F1`, `F1b`, `F2`, `F2b`, `F3`, `F4`, `F6`, `F8`, `F9` (`621/621`, 0 failed); `ChromeCDPClient.secretMessageRegexes` widened for bare `token=`; `Session.swift` `let bid` silenced `#VariableNeverMutated`.
- Re-verified `debrief/repros/v33-repro-js-bypasses.sh` caught the `getRootNode`-less Shadow DOM case (`F2b` fixed via `nodeShadowHosts`) and revealed a Python double-unescape quirk on `escId` (Swift emits valid `id.replace(/\\/g, "\\\\")`).

## Learning folded back

- `CLAUDE.md`: already 3 lines pointing to `debrief/{HANDOFF,NEXT-STEPS,LEARNINGS}.md` (updated to `v3.3.0` + new CLI modes).
- Project skill: `plugin/skills/computer-use/SKILL.md` updated to `v3.3.0`.
- Context-index: no local context-index on macOS.
- Retro archive: appended 2026-12-26 `agy-computer-use` v3.3.0 entry to `references/retro-archive.md`.

## Action log

- Surveyed 9 user-listed + broader 2025–2026 computer-use repos against `agy-cu` v3.2.0.
- Implemented v3.3.0 baseline (`8c592b6`), trimmed `serverInstructions` to `1,520 B`, fixed `AXEngine.trustReach()` / `isEndpointReachable` / `CoordinateSpace.*` constructors (`613/613`).
- Cloned to `/tmp/agy-cu-review-v33`, ran adversarial review, reproduced & archived repros, deleted clone after symlink scan (`/tmp/agy-cu-review-v33/.build/release`).
- Applied fixes #1–#10 + `F2b` (`28c9839`), re-ran `make test && bench_v3.mjs && make install` (`621/621`, `86.3%`, `1.65x`), checked `--cli doctor` & hygiene.

# Session log: 2026-12-31 — Magic-Scraper Controls & Review Fixes

Implemented 7 `magic-scraper`-inspired controls (`3ac9582`), ran a fresh isolated adversarial review, fixed `#1`–`#9` and `#12` in a dedicated git worktree (`e350d2e`), verified via unit tests and live headless soak harness, and installed locally. Peer commits `e622e22`–`7cd6291` landed cleanly on `main` in parallel.

## Findings triage (`3ac9582` adversarial review)

| # | sev | file:line | defect | trigger | repro / proof | triage |
|---|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:4173` | `redactSecrets` returned unredacted objects past `depth > 8`; missed `x-api-key`, `jwt`, `bearer`, `csrf`, `access-key` | `structured: true` deep/header keys | `repro_1_hydration_bugs.py` -> fixed `e350d2e` (all 8 `False`, `[MAX_DEPTH]`) | fixed |
| 2 | high | `ChromeBridge.swift:4214` | `JSON.stringify(hydParts)` outside `try/catch`; circular refs crashed extract | `structured: true` circular global | `repro_1_hydration_bugs.py` -> fixed `e350d2e` (`isError=False`, `[CIRCULAR]`) | fixed |
| 3 | high | `Session.swift:4081,4348` | Prompt-injection scan omitted `microdata` (and `hydration_preview`) | Malicious `[itemprop]` text | `repro_1_hydration_bugs.py` -> fixed `e350d2e` (`injection_warning: true`) | fixed |
| 4 | high | `ChromeBridge.swift:5910` | `expected_format` did not strip leading `.` (`.csv`/`.pdf` bypassed quarantine) | `downloads(expected_format: ".csv")` | `repro_2_download_inspect.py` -> fixed `e350d2e` (`quarantined: true`) | fixed |
| 5 | high | `ChromeBridge.swift:5867` | Missed UTF-8 BOM, leading HTML comments, `<script>` redirects | HTML interstitial saved as `.csv` | `repro_2_download_inspect.py` -> fixed `e350d2e` (`quarantined: true`) | fixed |
| 6 | med | `ChromeBridge.swift:3777` | `classifyHTMLPageStatus` regex/order bugs (`overflow-hidden`, `aria-hidden="false"`, comments before inert tags, `display:none`, unquoted `src`, `<pre>`-only page) | Real-world HTML | `repro_3_swift_guards.py` -> fixed `e350d2e` (7/7 cases exact) | fixed |
| 7 | med | `ChromeBridge.swift:4559` | Stale `window.__tandemLastMutation` across consecutive `settle_ms` checks; permanent observer | Two `settle_ms` calls on same page | `repro_3_swift_guards.py` -> fixed `e350d2e` (resets on new `runId`, disconnects) | fixed |
| 8 | med | `OutputGuard.swift:100` | RFC 6901 `"/"` returned root; array indices allowed `"01"`/`"+0"` | `read_spill` pointer queries | `repro_4_spill_and_mcp.py` -> fixed `e350d2e` (`EMPTY_KEY_VALUE`, indices rejected) | fixed |
| 9 | med | `ChromeBridge.swift:4214` | >16 KB hydration silently switched object to truncated string | Large `__NEXT_DATA__` | `repro_1_hydration_bugs.py` -> fixed `e350d2e` (`hydration_state: null`, `hydration_preview`) | fixed |
| 10 | med | `ChromeBridge.swift:6090` | `networkBody` caps at 64 KB before `SpillStore`; missing taint metadata | >64 KB CDP body | Pinned-only static read | deferred |
| 11 | low | `Session.swift:4428` | `track_popups` skipped when `verifyExpect` throws | Popup + failed `expect` | Pinned-only static read | deferred |
| 12 | low | `MCPProtocol.swift:564` | Non-object MCP `arguments` coerced to `[:]`; stale `read_only` description | Malformed MCP client | `repro_4_spill_and_mcp.py` -> fixed `e350d2e` (`INVALID_PARAMS`) | fixed |

## Verification & action log

- Baseline `3ac9582`: `838/838 passed, 0 failed`; `benchmarks/mcp_soak_recovery.py` passed (`PROFILES_PASS`, `SOAK_PASS`, `HEADLESS_PASS`, `ORPHANS_NONE`).
- Fresh reviewer subagent cloned `3ac9582` into `/private/tmp/tandem-review-3ac9582` (0 symlinks, 0 orphans); repros `repro_1`–`repro_4` independently reproduced before fixing.
- Detected peer writer compiling `e622e22` in main checkout; applied fixes in isolated worktree `/private/tmp/tandem-wt-fixes` (`e350d2e`).
- Worktree verification: `846/846 passed, 0 failed`, `repro_1`–`repro_4` all clean, `benchmarks/mcp_soak_recovery.py` exit `0`.
- Fast-forwarded `main` to `e350d2e`, removed worktree and reviewer scratch (`0` symlinks).
- Main checkout verification: `swift build -c release` (0 warnings in touched files; 1 pre-existing `Thread.sleep` warning at `tandem-tests/main.swift:4300`), `846/846 passed, 0 failed`, `SOAK_PASS calls=50 p50=0.33ms p95=3.64ms mean=1.67ms`, `HEADLESS_PASS` (`orphan_count=0`), `bash scripts/install.sh`, `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`, `chrome_running: true`), `pgrep -fl "tandem-headless-"` empty.

## Proof receipts

- **846/846 native checks + 50-call stdio-MCP soak green:** `SOAK_PASS calls=50 p50=0.33ms p95=3.64ms mean=1.67ms`, `84%` minimal schema byte reduction (`4/16` tools), `HEADLESS_PASS` with `orphan_count=0`.
- **9 of 12 adversarial review findings caught and closed pre-push:** deep secret leakage, circular-state crash, microdata injection gap, `.csv`/`.pdf` & BOM/comment/script download quarantine bypasses, HTML classifier regexes, stale `settle_ms` observer, RFC 6901 pointer edge cases, and non-object MCP args.
- **Zero-regression local deploy:** `scripts/install.sh` + `tandem --cli doctor` returned `overall_ready: true`, `ax_reach: "all"`, and `chrome_running: true` with zero orphaned headless Chrome processes.

# Hand-off: agy-computer-use

Updated 2026-12-26. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`GripGuard.swift`, `AXEngine.swift`, `Policy.swift`, `CaptureEngine.swift`, `InputEngine.swift`, `ControlPlane.swift`, `Session.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `SessionJournal.swift`, `StuckDetector.swift`, `RecipeStore.swift`, `OutputGuard.swift`, `Drivers.swift`, `RemoteNode.swift`, `MCPProtocol.swift`) | `agy-cu` v3.2.0: 5 OnlyTerp-inspired resilience/verification controls + 5 v3.1 NOCA controls + 9 v3.0 pillars |
| Entrypoint & CLI modes | `Sources/agy-cu/main.swift` | Concurrent stdio dispatch, `--osa-worker`, `--grip-helper`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|apps\|reap\|replay\|export-fault\|recipes\|approvals\|approve <id>` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 579 deterministic checks across v2.x, v3.0, v3.1, v3.2, and Step-2 review regressions |
| v3 benchmark harness | `benchmarks/bench_v3.mjs` | Measures schema bytes, concurrent reads, Unix-socket daemon IPC, journal replay, and warm `--osa-worker` vs subprocess Chrome `tabs` |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v3.2.0 (`16` full / `4` minimal MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Repros | `debrief/repros/verify-v32-onlyterp-review.sh`, `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift`, `debrief/repros/verify-v31-inspirations-publish.py` | Step-2 v3.2 adversarial review repros, live Chrome lifecycle check, public URL verifiers, and `PlanCache` menu `stateHash` repro |

## External artifacts (outside this repo)

- **v3.2.0 OnlyTerp social pack (DRAFTS ONLY, nothing posted):**
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/linkedin_onlyterp_v32.txt` (`You:Me=14.00`, `grade=6.4`, `0` hits, `PASS`) + `linkedin_onlyterp_v32_comment1.txt`
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/x_onlyterp_v32.txt` (`You:Me=3.00`, `grade=3.8`, `0` hits, `PASS`) + `x_onlyterp_v32_reply1.txt`
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/agy_cu_racecar_v32_onlyterp.png` (`1344×756` PNG, Warm Paper `#f5f4f0`, verified typo-free at high res)
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/naming_brainstorm.md` (16 candidates; top 3: `Axle`, `Pitlane`, `Tandem`)
- **v3.1.0 published pack (2026-12-21):** LinkedIn `urn:li:activity:7540877603138654209`, X `2135111796101157170` + reply `2135112046773686306`.

## Key SHAs (`main`, unpushed above `f6e73f8`)

- `f6e73f8`: `origin/main` v3.1.0 debrief baseline.
- `d6cce19`: `feat(v3.2)` — 5 OnlyTerp-inspired controls (`AXTrustReach`, `GripGuard`, context-aware destructive/vault/exfil guards, `MutationOutcome`, `SCStreamFrameInfo.dirtyRects` + `dirty_crops`).
- `b9e8e40`: `fix(v3.2)` — Step-2 review fixes (dot-path `AXSheet` scoping, `chromeSensitiveSignals` parity + vendor-scoped PM exemptions, whitespace-stripping key aliases, `YYYYMMDD` skip + `0x` hex/subdomain/prefixed base64 URL exfil + `extract_page` secret replacement, `/issues/404` redirect precision, `README.md`/`CLAUDE.md` updates; 579/579 tests).

## Run and verify

```bash
make test                         # Build release binary and run 579 native unit tests
make install                      # Stage, codesign, install binary + plugin + skill
node benchmarks/bench_v3.mjs      # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                  # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
agy-cu --profile minimal          # Core 4 schema mode (-87% bytes)
agy-cu --daemon                   # Shared AF_UNIX daemon (0600, same-UID peer check)
agy-cu --cli status               # Check AX, ax_reach, screen recording, displays, version
agy-cu --cli reap                 # Sweep orphaned ephemeral tabs from crashed journals
agy-cu --cli approvals            # List pending exact-call approvals
agy-cu --cli approve <apr_id>     # Approve a single-use state-bound CONFIRM_REQUIRED call
```

Verification status (2026-12-26 PT, commit `b9e8e40`):
- `make test`: `579/579 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings).
- `node benchmarks/bench_v3.mjs`: exit `0`; `profile_schemas` `21,794 B` -> `2,836 B` (`87%` cut); `concurrent_reads` `8/8 ok` in `44.7 ms`; `daemon_ipc` `0.037 ms` p50 (`0.03 ms` min, 39 pings); `journal_fold` 200 events in `53.64 ms`; `chrome_tabs_osa` warm `166.6 ms` vs subprocess `265.57 ms` (`1.59x`).
- `make install`: installed v3.2.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` reports `ok: true, version: "3.2.0", ax: true, ax_reach: "all", screen_recording: true, tier: "ax+vision+capture"`.
- Hygiene: `pgrep -fl "grip-helper"` = `none`; `~/.cache/agy-cu/approvals.json` = `clean`.
- Backup zip: `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261226-0955-1e4a650.zip` (`1746 KB`, `68 files`, `HEAD 1e4a650`, `--no-drive`).

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `dirty_crops: true` applies only to warm `SCStream` frames whose merged dirty-rect union area is `< 50%` of the frame.
- `make bench-quick` (idle desktop Calculator/TextEdit + 13 held-out fault traps) was not re-run on v3.2.0.
- `chrome_cdp` requires Chrome launched with `--remote-debugging-port=9222`; otherwise falls back to `--osa-worker`.
- Pre-v3.2 live MCP host sessions retain their old binary until restarted.
- `ResourceLeaseTable.acquireTab` exists and is unit-tested, but not yet wired into `cu_chrome` handlers.

## Decisions in force

- Keep `GripReaperClient` disabled in unit tests (`enableGripHelper: false` when `startEventTap == false`, plus skipping `agy-cu-tests` binary name) and test EOF recovery via in-process POSIX `pipe()`.
- Keep `publicPasswordManagerVendor(_:)` vendor-scoped so one vendor's marketing host never suppresses another vendor's vault title.
- Keep `chromeSensitiveSignals` in parity with Swift vault rules and apply exact public-prefix exemptions inside AppleScript prechecks (`atomicJSScript`, `atomicJSFileScript`).
- External social posts refer to `agy-cu` as `"my open MIT Mac engine"` in main bodies (repo name/link and OnlyTerp links in Comment 1 / Reply 1), following the 2026-12-21 Gold-Standard Post Bar.

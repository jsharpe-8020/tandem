# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-26 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/TandemCore/` (`AXEngine.swift`, `EventTapWatchdog.swift`, `ActionRunner.swift`, `StuckDetector.swift`, `Session.swift`, `Policy.swift`, `MCPProtocol.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `CaptureEngine.swift`, `OutputGuard.swift`, `SessionJournal.swift`, `GripGuard.swift`, `ControlPlane.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `RecipeStore.swift`, `Drivers.swift`, `RemoteNode.swift`, `AuditLog.swift`, `PlanCache.swift`, `InputEngine.swift`, `ScriptEngine.swift`, `OwnedResources.swift`, `Coordinates.swift`, `Errors.swift`, `EventObserver.swift`) | Tandem v3.3.0: ecosystem browser grounding, WebMCP, prompt-injection scrubbing & taint escalation, zero-ML SoM/`zoom_ref`, unified Chrome/desktop seam, tab leases, `CDPNetworkTracker`, SCK indicator pill filter, cyclic `StuckDetector` tracking, plus v3.2/v3.1/v3.0 controls |
| Entrypoint & CLI modes | `Sources/tandem/main.swift` | Concurrent stdio dispatch, `--osa-worker`, `--grip-helper`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|recipes\|approvals\|approve <id>` |
| Native unit test suite | `Sources/tandem-tests/main.swift` | 628 deterministic checks across v2.x–v3.3, live-bench regressions, and Tandem rename compat/review checks |
| Benchmark harnesses | `benchmarks/bench_v3.mjs`, `benchmarks/run_benchmarks.mjs` | Schema/IPC/concurrency/journal/OSA microbench + real Calculator/TextEdit & 13 held-out fault traps |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/mcp_config.json.template`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Keeps `computer-use` slot and `cu_*` tools; installs `tandem` binary + `agy-cu -> tandem` symlink |
| Compatibility layer | `Policy.swift` (`TandemEnv`), `OSAScriptCache.swift`, `GripGuard.swift` | `TANDEM_*` env vars fall back to `AGY_CU_*`; `~/.config/tandem/policy.json` falls back to `~/.config/agy-cu/policy.json` (dangling primary symlink fails closed); both binary names and policy paths stay protected |

## External artifacts updated (drafts only, nothing posted)

- `/Users/johnsharpe/work/launch-agy-cu/drafts/linkedin_onlyterp_v32.txt` + `linkedin_onlyterp_v32_comment1.txt` (updated to Tandem; Perry Marshall PASS `grade=6.6`).
- `/Users/johnsharpe/work/launch-agy-cu/drafts/x_onlyterp_v32.txt` (`grade=3.8` PASS, 750 chars — requires X Premium long post) + `x_onlyterp_v32_reply1.txt` (`grade=1.1` PASS).
- `/Users/johnsharpe/work/launch-agy-cu/drafts/agy_cu_racecar_v32_onlyterp.png` (`1344×756`, Warm Paper).
- Global rules/skills updated: `~/.gemini/GEMINI.md`, `~/Work/.agents/plugins/8020lab-ops/{hooks/agy_safety_gate.py,skills/social-demo-publishing/SKILL.md}` (`test_hooks.py` 14/14 OK), `~/Work/.claude/skills/{publish-x-linkedin,cal-com-settings}/SKILL.md`.

## Key SHAs (`main`, `jsharpe-8020/tandem`, `/Users/johnsharpe/Work/tandem`)

- `0367962`: pre-rename `origin/main` baseline (`55210ee` SCK pill filter + cyclic `StuckDetector` + Calculator pre-reset, `e51577a` debrief, `0367962` backup path).
- `e5f249d`: `chore(rename)` — `AgyCUCore -> TandemCore`, `agy-cu* -> tandem*`, `Package.swift`, `Makefile`, `scripts/install.sh`, docs, SVGs, benchmarks, `agy-cu -> tandem` compat alias.
- `333a043`: `fix(rename)` — narrow SCK pill filter to `<=80×28` `"Window"` (`AXEngine.isScreenCaptureIndicatorPill` shared with `EventTapWatchdog`), fail closed on dangling `policy.json` symlink (`Darwin.lstat`), fix `TANDEM ARCADE SCOREBOARD` banner, restore CLI modes in `CLAUDE.md`, `README.md` `628/628`.

## Run and verify

```bash
make test                                  # Build release binary and run 628 native unit tests
make install                               # Install tandem + agy-cu symlink into computer-use plugin
node benchmarks/bench_v3.mjs               # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                           # Live Calculator/TextEdit + 13 held-out fault traps
tandem --cli doctor                        # Check AX, ax_reach, Screen Recording, Input Monitoring, Chrome/CDP
```

Verification status (2026-12-26 PT, commit `333a043`):
- `make test`: `628/628 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings).
- `node benchmarks/bench_v3.mjs`: exit `0`; `16`/`4` tools (`23,408 B` -> `3,202 B`, `86.3%` cut); `8/8` concurrent reads in `84.62 ms`; `daemon_ipc` `0.04 ms` p50; `journal_fold` `52.32 ms`; `chrome_tabs_osa` warm `96.69 ms` vs subprocess `198.55 ms` (`2.05x`).
- `make bench-quick` (exit `0`; `benchmarks/results.{json,csv}` restored after capture):
  - `tandem bench · Apple M6 · AX 5.398 ms · Calculator 9-op 215.44 ms · 13/13 traps · https://github.com/jsharpe-8020/tandem`
  - Arms: all three `5/5`; Calculator 9-op `passed: true` (`215.44 ms`, `val="45"`); TextEdit `passed: true` (`clipboard_sha_intact: true`); held-out faults `13/13`.
- `make install`: installed `tandem` v3.3.0 + `agy-cu -> tandem` symlink; `tandem --cli status`, `tandem --cli doctor` (`overall_ready: true`), and `agy-cu --cli status` all `ok: true, version: "3.3.0"`; `grip-helper: none`; `approvals.json: absent`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261226-2004-8105770.zip` (`1824 KB`, `72 files`, `HEAD 8105770`, `--no-drive`).

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `chrome_cdp` requires Chrome with `--remote-debugging-port=9222` (`chrome_cdp_reachable: false`); sync Apple Events cannot await async WebMCP promises (`ASYNC_TOOL_REQUIRES_CDP`).
- Open MCP host sessions keep their old binary until restarted; `~/.cache/tandem/*` starts fresh (no auto-migration from `~/.cache/agy-cu/*`).

## Decisions in force

- Keep `cu_*` MCP tool names and `computer-use` plugin slot unchanged.
- Keep `serverInstructions` `< 2,048 B` (`1,446 B` stripped) preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Keep `agy-cu -> tandem` symlink, `TANDEM_*` -> `AGY_CU_*` env fallback, and `~/.config/tandem/policy.json` -> `~/.config/agy-cu/policy.json` fallback.

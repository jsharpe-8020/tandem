# Hand-off: agy-computer-use

Updated 2026-12-26. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`ChromeBridge.swift`, `OutputGuard.swift`, `CaptureEngine.swift`, `ChromeCDPClient.swift`, `Session.swift`, `SessionJournal.swift`, `MCPProtocol.swift`, `GripGuard.swift`, `AXEngine.swift`, `Policy.swift`, `InputEngine.swift`, `ControlPlane.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `StuckDetector.swift`, `RecipeStore.swift`, `Drivers.swift`, `RemoteNode.swift`) | `agy-cu` v3.3.0: ecosystem browser grounding (`elementsFromPoint`, `compact`/`delta`, `click_index`/`type_index`, `audit_layout`), WebMCP (`webmcp_list`/`webmcp_call`), hidden-text prompt-injection scrubbing & taint escalation, zero-ML Set-of-Marks & `zoom_ref`, unified Chrome/desktop seam & tab leases, `CDPNetworkTracker`, plus all v3.2/v3.1/v3.0 controls |
| Entrypoint & CLI modes | `Sources/agy-cu/main.swift` | Concurrent stdio dispatch, `--osa-worker`, `--grip-helper`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|recipes\|approvals\|approve <id>` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 621 deterministic checks across v2.x, v3.0, v3.1, v3.2, v3.3, and Step-2 review regressions (`F1`–`F9`) |
| v3 benchmark harness | `benchmarks/bench_v3.mjs` | Measures schema bytes, concurrent reads, Unix-socket daemon IPC, journal replay, and warm `--osa-worker` vs subprocess Chrome `tabs` |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v3.3.0 (`16` full / `4` minimal MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Repros | `debrief/repros/v33-repro-js-bypasses.sh`, `debrief/repros/v33-repro-static-checks.sh`, `debrief/repros/verify-v32-onlyterp-review.sh`, `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift`, `debrief/repros/verify-v31-inspirations-publish.py` | Step-2 adversarial review repros and historical evidence scripts |

## External artifacts (outside this repo)

- **v3.2.0 OnlyTerp social pack (DRAFTS ONLY, nothing posted):**
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/linkedin_onlyterp_v32.txt` + `linkedin_onlyterp_v32_comment1.txt`
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/x_onlyterp_v32.txt` + `x_onlyterp_v32_reply1.txt`
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/agy_cu_racecar_v32_onlyterp.png` (`1344×756` PNG, Warm Paper `#f5f4f0`)
  - `/Users/johnsharpe/work/launch-agy-cu/drafts/naming_brainstorm.md` (top 3: `Axle`, `Pitlane`, `Tandem`)
- **v3.1.0 published pack (2026-12-21):** LinkedIn `urn:li:activity:7540877603138654209`, X `2135111796101157170` + reply `2135112046773686306`.

## Key SHAs (`main`, unpushed above `f6e73f8`)

- `f6e73f8`: `origin/main` v3.1.0 debrief baseline.
- `d6cce19` / `b9e8e40` / `1e4a650` / `c75613a`: v3.2.0 OnlyTerp controls + Step-2 fixes + debrief/backup.
- `8c592b6`: `feat(v3.3)` — ecosystem grounding, WebMCP, prompt-injection hygiene, taint escalation, zero-ML SoM/`zoom_ref`/`ax_sparse`, Chrome-desktop seam, tab leases, `CDPNetworkTracker`, `--cli doctor` & `--cli export-trajectory`.
- `28c9839`: `fix(v3.3)` — Step-2 review fixes (real `SessionJournal` schema + symlink refusal + bare `token=` redaction, Shadow DOM occlusion `nodeShadowHosts`, 6 CSS/DOM hiding bypasses + hidden `h1`, `domHashHelperJS` custom clickables, fail-closed `chrome_tab_id`, `confirm_token` on `cu_scope`/`cu_file_pick`, `window_index`/`tab_index` lease resolution + `close_after`/`close_window` release & journal close, full-field taint scan + regex variants, `ELEMENT_DISABLED` on `click_index`/`type_index`, sheet-hosting `AXSheet` window lookup, `README.md` `621/621`).

## Run and verify

```bash
make test                                  # Build release binary and run 621 native unit tests
make install                               # Stage, codesign, install binary + plugin + skill
node benchmarks/bench_v3.mjs               # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                           # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
agy-cu --cli doctor                        # Check AX, ax_reach, Screen Recording, Input Monitoring, Chrome/CDP + deep links
agy-cu --cli status                        # Inspect live permissions, drivers, displays, version
agy-cu --cli export-trajectory <file>      # Convert real SessionJournal JSONL to agy-cu-trajectory-v1 JSON
agy-cu --cli reap                          # Sweep orphaned ephemeral tabs from crashed journals
agy-cu --cli approvals                     # List pending exact-call approvals
agy-cu --cli approve <apr_id>              # Approve a single-use state-bound CONFIRM_REQUIRED call
```

Verification status (2026-12-26 PT, commit `28c9839`):
- `make test`: `621/621 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings).
- `node benchmarks/bench_v3.mjs`: exit `0`; `profile_schemas` `16`/`4` tools, `23,408 B` -> `3,202 B` (`86.3%` cut); `concurrent_reads` `8/8 ok` in `81.26 ms`; `daemon_ipc` `0.045 ms` p50 (`0.035 ms` min, 39 pings); `journal_fold` 200 events in `54.05 ms`; `chrome_tabs_osa` warm `166.5 ms` vs subprocess `274.7 ms` (`1.65x`).
- `make install`: installed v3.3.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` reports `ok: true, version: "3.3.0", ax: true, ax_reach: "all", screen_recording: true, tier: "ax+vision+capture"`.
- `--cli doctor`: exit `0`; `overall_ready: true, ax: true, ax_reach: "all", screen_recording: true, input_monitoring: true, chrome_running: true, chrome_cdp_reachable: false`.
- Hygiene: `pgrep -fl "grip-helper"` = `none`; `~/.cache/agy-cu/approvals.json` = `absent`.
- Backup zip: `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261226-1743-08b3784.zip` (`1800 KB`, `71 files`, `HEAD 08b3784`, `--no-drive`).

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `make bench-quick` (idle desktop Calculator/TextEdit + 13 held-out fault traps) was not re-run on v3.3.0.
- `chrome_cdp` requires Chrome launched with `--remote-debugging-port=9222`; sync Apple Events cannot await async WebMCP promises (`ASYNC_TOOL_REQUIRES_CDP`).
- `cu_chrome(action:'eval')` does not yet block direct `window.__agyDomRefs.items[0].click()` or `navigator.modelContext.callTool(...)` calls; see `NEXT-STEPS.md`.
- Pre-v3.3 live MCP host sessions retain their old binary until restarted.

## Decisions in force

- Keep `serverInstructions` under `2,048 B` (`1,520 B` on v3.3.0) while preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Keep `dom_snapshot` `compact` and `delta` defaulting to `false` for backwards compatibility.
- Draw Set-of-Marks badges strictly before `redactSecretRects` in `CaptureEngine.renderImage` and pre-exclude nodes overlapping secret rects.
- Keep `ResourceLeaseTable` tab lease cleanup paired with `journal.recordTabClosed` on `close_tab`, `close_window`, and `close_after`.
- `debrief/repros/v33-repro-js-bypasses.sh` retains a Python `.replace(r"\\", "\\")` quirk that double-unescapes Swift's valid `escId` regex literal; Swift runtime emission is verified valid (`id.replace(/\\/g, "\\\\")`).

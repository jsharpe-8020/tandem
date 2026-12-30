# Next steps: Tandem

Updated 2026-12-29 PT. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity/Claude/Cursor sessions hold the prior binary in memory until restarted, so live calls won't emit `in_script`, `gap_is_idle`, or multi-release summaries until relaunched. First action: restart active sessions so `mcp_config.json` launches the updated `tandem` v3.4.0 binary.
2. **Review Tandem PostHog dashboard & decide Round-2 RL items — Owner: Founder.** Why: de-duplicated `rl_playbook.md` (`3,172` calls, `70` sessions) confirms LLM inter-call think gaps (`393.5 min`) dwarf Tandem exec (`23.4 min` top-level / `30.8 min` incl. nested) and highlights `cu_chrome.new_tab` (`1,256 ms` p50) and `upload_file` (`20.4%` err). First action: run `tandem --cli dashboard --open`, mark Approve/Defer/Done in the **RL Autopilot Backlog** tab, and copy Markdown back into the next session.
3. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) & async WebMCP — Owner: Agent.** Why: `chrome_cdp_reachable` is `false`, so CDP `dom_snapshot`/`waitForNetworkIdle` and async WebMCP remain unit-tested only. First action: launch an isolated Chrome profile on port `9222` and compare latency against `osa_worker`.
4. **Staged v3.2/v3.4 social drafts — Owner: Founder.** Why: staged drafts in `~/Work/launch-agy-cu/drafts/` cite `579/579` (stale vs `659/659`). First action: decide whether to ship drafts as v3.2 recap or leave superseded by `launch-tandem-speed-2026-12-29` and `launch-diy-posthog-2026-12-29`.

## Completed (2026-12-29 PT)

- **#15 (`ChromeBridge.swift`, `Session.swift`, `main.swift`):** From the 234-call live publishing marathon telemetry (`session 9777910b`: `75.2 s` exec vs `1,629.5 s` / `95.6%` LLM turn wait, `30` `cu_chrome.eval` streaks = `146` calls, `2/15` `upload_file` `NO_FILE_INPUT` async-modal races): extracted `ChromeBridge.uploadFileScript(...)` and added bounded post-trigger polling (`8 × 100 ms` without re-clicking `trigger_selector`); added `CUSession.recordChromeOptimizationStreak(...)` to emit a `cu_script` batching hint after `3` consecutive top-level `cu_chrome.eval` calls on the same tab (skipping `inScript: true` and preserving `fill_fields` hint on `type_index`). `671/671` tests green (default + `TANDEM_TELEMETRY=0`).
- **#14 (`ChromeBridge.swift`, `main.swift`):** Fixed `extract_page(clean: true)` dark-mode frosted pill stripping (`effectiveBgColor` alpha threshold `> 0.1` -> `>= 0.85`) and scrolled/tall-page clipping (document-space coordinates via `scrollX`/`scrollY` and `scrollWidth`/`scrollHeight` with `-2000` off-screen bound so scrolled-above `<h1>` and lower cards survive while `top: -9999` injections remain stripped). Added regressions F3b & F3c. `669/669` tests green (default + `TANDEM_TELEMETRY=0`).
- **#13 (`ChromeBridge.swift`, `Session.swift`, `MCPProtocol.swift`):** Wired `headless_scrape` (isolated `--headless=new` + `cdp_cpp` + passive network capture + `evalWrapperJS` unwrapping), `network_responses`, `network_body`, `extract_page(clean:true)` (Rufus/nav boilerplate stripping + `og_title`/`json_ld`), `closeTab` `direct_ae` fast path (when `!checkUserViewing`), and `direct_ae` `.needsHuman` vs `.deniedApp` parity. Live-verified on Craigslist Tacoma (`200` listings, `sapi.craigslist.org` captured, `0` leaked processes) and 12-city Sun Belt 1995–97 F-350 7.3L hunt (`13` verified 4x4 LB 7.3Ls). `667/667` tests green.
- **#12 (`Sources/CTandemFast/` + `ChromeBridge.swift` + `ChromeCDPClient.swift`):** Added pure C Mach-port Apple Events (`direct_ae`) and C++17 strict-loopback RFC 6455 POSIX `TCP_NODELAY` WebSocket CDP (`cdp_cpp`) plus `ManagedHeadlessChrome` (`--headless=new`) and CDP network/AX/preload helpers. Fixed recursive `NSLock` deadlock in `ChromeCDPClient.getOrCreateConnection` caught by unit test. Dropped unused `pnam` AE roundtrip (`eval` `48.86 ms` -> **`32.07 ms`**, `tabs` `969.98 ms` -> **`100.05 ms`**, `cdp_cpp` `eval` **`0.151–0.186 ms`**). Live-verified on Prime Sports (16/16 detail pages) and Craigslist SF Bay (`sapi.craigslist.org/web/v8/postings/search/full`). `663/663` tests pass (default + `TANDEM_TELEMETRY=0`).
- **#7 (`scripts/tandem_hog.py`):** `f-source` now projects per-source `by_source` maps, `.rec-ev` wraps cleanly at 390px (`visual-qa.mjs`: 0 findings), nested `cu_script` calls are excluded from totals/streaks, and native-vs-backfill dedup now matches `(tool_action, round(timing_ms, 1))` within the execution time window (eliminating `254` ghost backfill duplicates incl. all `27` `cu_script` rows).
- **#10 (`Sources/TandemCore/{ChromeBridge,Session}.swift`):** `osa_exec` now accumulates across all Chrome AppleScript actions via `ChromeBridge.consumeOsaExecMs()`, and `audit.jsonl` records `timing_ms` on `finalizeMutation`, `cu_run`, `cu_file_pick`, and CDP-only `tabs`.
- **Telemetry fixes (`TelemetryStore.swift`):** `in_script` tagging + legacy overlap dedup, finish-to-start `ms_since_prev` (`gap_is_idle: true`), multi-release `session_summary`/`latest_rl_hints.json` refresh, `respectEnv` flag so `TANDEM_TELEMETRY=0` passes `659/659` tests, and `.tmp` unlink on failed rename.
- **Runtime/security polish:** `validateJavaScript` blocks direct `__agyDomRefs` / `navigator.modelContext.callTool`; `ScriptEngine` adds `cu.chromeWait` and `cu.chromeFill`; `Session` emits `optimization_hint` after 2 consecutive `type_index` calls on the same tab; `SKILL.md` updated.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Refresh staged drafts in `~/Work/launch-agy-cu/drafts/` to v3.4.0 (`659/659` + PostHog) or publish as v3.2 recap? | Founder | External social posts |

## Deferred findings from review

- **Low/v3.3:** `ActionRunner.swift:599` ticking-clock theoretical `repeat_noop` suppression.

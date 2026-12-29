# Next steps: Tandem

Updated 2026-12-29 PT. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity/Claude/Cursor sessions hold the pre-v3.4 binary in memory until restarted, so live `cu_chrome.eval` stays on the slow O(N) loop and does not emit native PostHog telemetry. First action: restart active sessions so `mcp_config.json` launches `tandem` v3.4.0.
2. **Review Tandem PostHog dashboard & decide Round-2 RL items — Owner: Founder.** Why: `rl_playbook.md` shows LLM inter-call think gaps (`~352 min`) still dwarf Tandem execution (`~15 min`) and highlights `cu_chrome.new_tab` (`1,256 ms` p50) and `upload_file` (`22.2%` err). First action: run `tandem --cli dashboard --sync --open`, mark Approve/Defer/Done in the **RL Autopilot Backlog** tab, and copy Markdown back into the next session.
3. **Fix dashboard `f-source` per-source recomputation & expand `osa_exec` / `audit.jsonl` timing coverage — Owner: Agent.** Why: Step-2 review findings #7 and #10 leave `f-source` filtering over combined stats and omit `osa_exec` on non-index Chrome actions plus `timing_ms` on `finalizeMutation`/`cu_run`/`cu_file_pick` audit lines. First action: replay `debrief/repros/v34-repro-source-filter-and-phases.py`, add `by_source` maps in `scripts/tandem_hog.py`, and record `osa_exec` around `runAppleScript` in `ChromeBridge.swift`.
4. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) & async WebMCP — Owner: Agent.** Why: `chrome_cdp_reachable` is `false`, so CDP `dom_snapshot`/`waitForNetworkIdle` and async WebMCP remain unit-tested only. First action: launch an isolated Chrome profile on port `9222` and compare latency against `osa_worker`.
5. **Harden `eval` direct DOM-ref/WebMCP calls & staged v3.2/v3.4 social drafts — Owner: Founder/Agent.** Why: minor v3.3 review note (`validateJS` direct `window.__agyDomRefs`/`navigator.modelContext.callTool`), and staged drafts in `~/Work/launch-agy-cu/drafts/` cite `579/579` (stale vs `652/652`). First action: decide whether to ship drafts as v3.2 recap or refresh to v3.4.0 (`652/652`, Tandem PostHog).

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Refresh staged drafts in `~/Work/launch-agy-cu/drafts/` to v3.4.0 (`652/652` + PostHog) or publish as v3.2 recap? | Founder | External social posts |
| Should `tandem_hog.py` keep `dashboard.html` at `0o600` and wrap `.rec-ev.mono` for narrow screens? | Agent (verify visually at 390px) | Mobile dashboard polish |

## Deferred findings from review

- **#7 (medium, `scripts/tandem_hog.py:1143`):** `f-source` filter hides rows without matching source events but displays combined counts/percentiles across both sources. Repro: `debrief/repros/v34-repro-source-filter-and-phases.py`.
- **#10 (low, `Sources/TandemCore/Session.swift`):** `osa_exec` recorded only for `click_index`/`type_index`/`fill_fields`; `audit.record` omits `timing_ms` for `finalizeMutation`, `cu_run`, and `cu_file_pick`. Repro: `debrief/repros/v34-repro-source-filter-and-phases.py`.
- **Low/v3.3:** `ActionRunner.swift:599` ticking-clock theoretical `repeat_noop` suppression; `ChromeBridge.validateJS` direct `window.__agyDomRefs`/`navigator.modelContext.callTool`; `latest_rl_hints.json` atomic `.tmp` leak only on disk-full.

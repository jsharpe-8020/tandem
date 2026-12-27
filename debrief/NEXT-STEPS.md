# Next steps: Tandem

Updated 2026-12-26 PT. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity/Claude/Cursor sessions keep the pre-rename `agy-cu` binary in memory until restarted. First action: restart active agent sessions so `mcp_config.json` launches `~/.gemini/config/plugins/computer-use/bin/tandem`.
2. **Review staged v3.2.0 Tandem social drafts before posting — Owner: Founder.** Why: drafts now name Tandem (`jsharpe-8020/tandem`) and pass `you_me_ratio.py` (`linkedin` `6.6`, `comment1` `6.6`, `x` `3.8`, `reply1` `1.1`), but cite `579/579` (accurate for v3.2.0 `b9e8e40`, stale vs HEAD v3.3.0 `628/628`) and `x_onlyterp_v32.txt` is 750 chars (requires X Premium). First action: decide whether to publish as v3.2.0 recap or update test count to `628/628` for v3.3.0, and confirm X Premium.
3. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) & async WebMCP — Owner: Agent.** Why: `chrome_cdp_reachable` is currently `false`, so `CDPNetworkTracker` and async WebMCP promises are unit-tested only. First action: launch an isolated Chrome profile on port `9222` and compare CDP `dom_snapshot`/`waitForNetworkIdle` latency vs `--osa-worker`.
4. **Harden `eval` direct DOM-ref/WebMCP calls & `click_index` dialog context — Owner: Agent.** Why: minor review notes flagged that `ChromeBridge.validateJS` does not block `window.__agyDomRefs` or `navigator.modelContext.callTool`, `click_index` passes `dialogContext: nil`, and `webmcp_call` checks only `toolName`. First action: add targeted deny tokens in `validateJS` and inspect nearest dialog/container text in `inspectDomIndexScript`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Ship staged drafts as v3.2.0 (`579/579`) or update to v3.3.0 (`628/628`)? | Founder | External social posts |
| Add verb-prefix phrases (`Click to Delete`, `Save & Post`, `Proceed to Buy`) to `Policy.firstWordActionRegex`? | Founder | Destructive-gate precision |

## Deferred findings from review

- `ActionRunner.swift:599` checking `!stepDiff.isEmpty`: a ticking clock inside a dead app could theoretically suppress `repeat_noop` (low-probability, not reproduced).
- Runtime cache dirs moved `~/.cache/agy-cu/*` -> `~/.cache/tandem/*` without auto-migration; `foreground.lock` splits only if an old un-replaced binary runs alongside `tandem`.
- `ChromeBridge.validateJS` direct `window.__agyDomRefs`/`navigator.modelContext.callTool`, `click_index` `dialogContext: nil`, and `webmcp_call` checking only `toolName` (low/hardening).

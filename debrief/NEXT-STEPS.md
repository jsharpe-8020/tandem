# Next steps: Tandem

Updated 2026-12-30 PT. Ordered by value. Each item: why, first action, owner.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity, Claude, and Cursor hosts keep the pre-`299dc27` binary in memory until relaunched, missing `send_to_back`, `eval` `args`, and the `waitForTabReady` fix. First action: restart active sessions.
2. **Decide remaining external social edits — Owner: Founder.** Why: LinkedIn Post `#02` Comment 1 (`7543829122565853184`) still says `"Starting-Line Race Demo"`, and `7` X replies plus `4` top-level X posts still say `"MIT"` (X offers no Edit on replies). First action: decide whether to delete/repost those items or leave as-is.
3. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) — Owner: Agent.** Why: `chrome_cdp` is `false` on the default Chrome profile, leaving CDP `dom_snapshot`, `waitForNetworkIdle`, and async WebMCP unit-tested only. First action: launch an isolated Chrome profile on port `9222` and benchmark against `direct_ae` / `osa_worker`.
4. **Review Tandem PostHog dashboard for Round-2 RL — Owner: Founder.** Why: `tandem --cli insights --since 1d` flags `28` slow `osa_worker` fallbacks (`>=4.5s`), `max_eval_streak=20`, and `cu_chrome.navigate` p50 `1013.82ms`. First action: run `tandem --cli dashboard --open` and mark items in **RL Autopilot Backlog**.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Replace/delete X replies & posts containing `"MIT"` and LinkedIn comment `"Starting-Line Race Demo"`? | Founder | External copy sweep closure |
| Harden `validateJavaScript` beyond defense-in-depth or accept current boundary? | Founder | Security model change in `ChromeBridge.swift` |
| Publish or retire stale drafts in `~/Work/launch-agy-cu/drafts/` (cite `579/579`)? | Founder | Legacy draft cleanup |

## Deferred findings from review

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `cu_chrome(eval)` `args` makes `d[args.k]` bypass regex/token checks in `validateJavaScript`; `w["fetch"]` was already reachable pre-`args`. Documented as defense-in-depth limit in `HANDOFF.md`.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL` instead of stamping a per-navigation JS token.
- **Low/v3.3 (`ActionRunner.swift:599`, deferred):** Theoretical ticking-clock `repeat_noop` suppression.

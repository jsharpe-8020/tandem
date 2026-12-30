# Session 2026-12-30: background-telemetry-and-send-to-back

Asked: Fix background launch/focus behavior, audit Tandem logs for wins, add `send_to_back`, fix/verify social posts, then run `/session-debrief`.
Delivered: 4 feature/fix commits (`4e90d5e`..`a7ef3a7`), Step-2 review fixes (`299dc27`), installed v3.4.0 binary, verified live social/portfolio edits.
Test suite at close: `make test` and `TANDEM_TELEMETRY=0 .build/release/tandem-tests` — `702/702 passed, 0 failed` (exit `0`).

## State re-checked at close

| item | evidence |
|---|---|
| Tandem repo & binary | `HEAD 299dc27` pushed to `origin/main`; installed via `scripts/install.sh` (`ax_reach: "all"`) |
| Live smoke (`example.com -> example.org`) | `nw_url: "https://example.com/"`, `nav_url: "https://example.org/"`, `stb_reason: "already_background"`, `close_ok: true`, `release_ok: true` |
| LinkedIn log-audit post (`7544144996497596416`) | Signed-out `curl`: `HTTP 200`, `MIT=0`, `race_demo=0`, `has_tandem=True`, `has_metric=True` |
| LinkedIn Lantern `#34` (`7523392798478307328`) | Signed-out `curl`: `HTTP 200`, `MIT=0`, `race_demo=0`, `has_lantern=True` |
| LinkedIn Pulse (`7543834379886772224`) | Signed-out `curl`: `HTTP 200`, `PostHog.Before=False`, `MIT=0`, `race_demo=0`, `ol=0`, `ul=14`, `imgs=29`, `pres=4` |
| X main/reply/article (`2138379458696610114`, `2138379528435351604`, `2138070007464841572`) | `api.fxtwitter.com`: all `HTTP 200`, `fx_code=200`, `MIT=0`, `race_demo=0`, `art_blocks=55` |
| Portfolio (`guides/recursive-iteration`, `guides/tandem-speed`) | Signed-out `curl`: both `HTTP 200`, `MIT=0`, `race_demo=0` |

## Review findings (`b25e4bd..a7ef3a7`, fresh clone)

| # | severity | where | defect | trigger (reach) | repro | triage |
|---|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:1563` | `waitForTabReady` short-circuited on stale `preURL` after async `setTimeout` navigation | normal use (`navigate` `wait_ready:true`) | `example.com/` -> `example.org` returned `example.com/` | fix now (`299dc27`) |
| 2 | medium | `ChromeBridge.swift:542-575,3947` | `eval` `args` lets `d[args.k]` bypass `validateJavaScript` regex checks | misuse | JSContext `d[args.k]` returned `secret=1` | accepted (defense-in-depth; documented) |
| 3 | medium | `Session.swift:3737` | `ensureChromeLaunched` dead on MCP path (`new_tab`/`new_window` threw `.outOfScope`) | normal use (Chrome stopped) | `git grep ensureChromeLaunched` | fix now (`299dc27`) |
| 4 | medium | `Session.swift:1395-1402` | `cu_scope(window_id, send_to_back:true)` tucked front Chrome window when `chrome_tab_id` omitted | normal use (`>=2` Chrome windows) | code trace (`resolvedChromeWinId == nil`) | fix now (`299dc27`) |
| 5 | medium | `ChromeBridge.swift:1449` | `sendWindowToBack` swapped Chrome windows even when another app was frontmost | normal use | code trace (`ONLY_CHROME_WINDOW` checked, multi-window missed) | fix now (`299dc27`) |
| 6 | medium | `ChromeBridge.swift:1985` | `navigate()` `direct_ae` ignored `-1712` and retried via `set_url` + AppleScript | normal use (Chrome >2s stall) | code trace vs `:4423` / `:5142` | fix now (`299dc27`) |
| 7 | low | `TelemetryStore.swift:782` | `direct_ae_pct` omitted `osascript` subprocess calls | normal use | red unit test got `0.0` (fixed JSON) / formula missed `osaSubprocessCalls` | fix now (`299dc27`) |
| 8 | low | `ChromeBridge.swift:1145` | `serializeEvalArgs` checked byte limit on wrapped `[args]` before `\u2028`/`\u2029` escaping | boundary input (`131,071 B`) | red unit test `ok131071=false` | fix now (`299dc27`) |

Verified clean: `compactToolTrace`, `handleScript` `OutputGuard`, `executeAtomicJS*` `-1712` guard, `cu_apps(open)` background default, `newTabScript`/`newWindowScript` `prevWinId` restore, `jsNavigateExpression` escaping, `liveFrontmostApp()`, `planSendToBack`, zero primary `NSWorkspace.shared.frontmostApplication` checks.

## Fixes applied (`299dc27`)

- #1: Added `normalizedNavigationURL` + `isNavigationReady` in `ChromeBridge.swift`; removed unused `wantPath`/`p`. Proof: 9 unit checks + live `example.com -> example.org`.
- #3: Allowed `new_tab`/`new_window` past `Session.swift:3737` after `policy.authorizeApp(pid: 0, ...)`; cleaned stray `new_window` `if action == "headless_scrape"` branch.
- #4: Routed `cu_scope` `send_to_back` to `ax.sendWindowToBack` when `resolvedChromeWinId == nil && chromeTabId == nil`.
- #5: Added `shouldSkipChromeSendToBack(liveFrontmostBundleId:)` guard before AppleScript in `sendWindowToBack`.
- #6: Checked `shouldFallbackDirectAEExec(osStatus: execStatus)` inside `navigate()` `direct_ae`.
- #7: Added `osaSubprocessCalls` to `directAETotal` denominator. Proof: unit test `30.0`.
- #8: Unwrapped and escaped `\u2028`/`\u2029` before checking `escaped.utf8.count <= maxBytes`. Proof: `ok131071=true, rej131073=true, rejEscaped=true`.

## Learning folded back

- `CLAUDE.md` pointer: already present (`4` lines). Project skill: none. Retro entry: appended to `retro-archive.md`.

## Action log

- Ran `make test` + `TANDEM_TELEMETRY=0` (`690/690` baseline), signed-out HTTP checks on all published URLs, and `tandem --cli insights --since 1d`.
- Cloned repo to `/private/tmp/tandem-debrief-review-1798665266`, ran fresh reviewer subagent, verified findings, deleted clone after zero-symlink check.
- Added red tests (#7, #8) -> observed `690/692` -> applied #1, #3–#8 -> `702/702` default + `TANDEM_TELEMETRY=0` -> installed + live smoke -> committed/pushed `299dc27`.
- Wrote debrief files, linted, committed, backed up to `~/Backups/tandem/`, appended `retro-archive.md`, ran final verifier.

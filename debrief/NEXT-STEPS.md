# Next steps: Tandem

Updated 2026-12-30 PT. All local engineering items and review fixes are complete, verified (`727/727`), installed across local harnesses, and pushed to `origin/main`. Only founder decisions remain.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity, Claude Code, Gemini CLI, and VS Code sessions keep the previous binary/config in memory until relaunched. First action: restart active sessions so the newly installed `tandem` binary and `claude` MCP entry (`name=tandem`) load.
2. **Decide whether to publish a GitHub release for `Tandem.dmg` — Owner: Founder.** Why: `mac/build/Tandem.dmg` builds cleanly locally, and `scripts/download_install.sh` points at GitHub Releases `latest/download/Tandem.dmg` (none published yet). First action: confirm version tag and release notes before running `mac/release.sh`.
3. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` is freshly regenerated (`4,281` calls, `by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.
4. **Optional: replace 8th X reply `2138006958292828443` — Owner: Founder.** Why: live X search spotted one additional Dec 29 reply (`0` likes, `13` views, under `2138006881016889380`) with `"MIT repo:"` below `"Show more"`; left untouched outside the approved 7-reply set. First action: say replace/delete or keep.

## Done (2026-12-30 external copy sweep)

- LinkedIn Post `#02` Comment 1 (`7543829122565853184`) edited in place to `"See the full benchmarks:"` (`pCount=16/16`, signed-out `curl` + reloaded tab verified clean).
- All `7` approved X replies deleted (`HTTP 404`) and reposted clean under original parents (`api.fxtwitter.com` verified `HTTP 200`, `MIT=0`, `urls_ok=True`).
- `4` top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) kept untouched per founder decision (`HTTP 200`).

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Cut and publish a GitHub release containing `Tandem.dmg`? | Founder | `scripts/download_install.sh` live URL |
| Replace 8th X reply `2138006958292828443` (`"MIT repo:"` below `"Show more"`)? | Founder | Final X reply sweep |

## Accepted findings (no action planned)

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

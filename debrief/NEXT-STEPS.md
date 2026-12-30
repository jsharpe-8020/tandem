# Next steps: Tandem

Updated 2026-12-30 PT. All local engineering items and review fixes are complete, verified (`727/727`), installed across local harnesses, and pushed to `origin/main`. Only founder decisions remain.

## Do next

1. **Restart open MCP host sessions — Owner: Founder.** Why: running Antigravity, Claude Code, Gemini CLI, and VS Code sessions keep the previous binary/config in memory until relaunched. First action: restart active sessions so the newly installed `tandem` binary and `claude` MCP entry (`name=tandem`) load.
2. **Decide whether to publish a GitHub release for `Tandem.dmg` — Owner: Founder.** Why: `mac/build/Tandem.dmg` builds cleanly locally, and `scripts/download_install.sh` points at GitHub Releases `latest/download/Tandem.dmg` (none published yet). First action: confirm version tag and release notes before running `mac/release.sh`.
3. **Decide remaining external social edits — Owner: Founder.** Why: LinkedIn Post `#02` Comment 1 (`7543829122565853184`) still says `"Starting-Line Race Demo"`, and `7` X replies plus `4` top-level X posts still say `"MIT"`. First action: choose keep vs replace/delete for those external posts.
4. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` is freshly regenerated (`4,281` calls, `by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Cut and publish a GitHub release containing `Tandem.dmg`? | Founder | `scripts/download_install.sh` live URL |
| Replace/delete X replies & posts containing `"MIT"` and LinkedIn comment `"Starting-Line Race Demo"`? | Founder | External copy sweep closure |

## Accepted findings (no action planned)

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

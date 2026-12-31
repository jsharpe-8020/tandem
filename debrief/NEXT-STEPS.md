# Next steps: Tandem

Updated 2026-12-30 PT. All local engineering items and round-2 review fixes (`31d3621`, `751/751`) are complete, release-installed, and pushed to `origin/main`. Only founder decisions remain.

## Do next

1. **Run `make install` and restart open MCP host sessions — Owner: Founder.** Why: radar hardening (`791/791`, local commit unpushed) is verified in `.build/release/` but not yet installed over the `v3.4.0` binary so live MCP sessions stayed uninterrupted. First action: run `make install` in `~/work/tandem` after open sessions close.
2. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` is freshly regenerated (`4,281` calls, `by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Done (2026-12-30 release & external copy sweep)

- GitHub release `v3.4.0` published (`https://github.com/jsharpe-8020/tandem/releases/tag/v3.4.0`, `Tandem.dmg` `2,952,921` bytes); `releases/latest/download/Tandem.dmg` verified `HTTP/2 200` with matching `content-length: 2952921`.
- LinkedIn Post `#02` Comment 1 (`7543829122565853184`) edited in place to `"See the full benchmarks:"` (`pCount=16/16`, signed-out `curl` + reloaded tab verified clean).
- All `8` X replies deleted (`HTTP 404`) and reposted clean under original parents (including 8th reply `2138006958292828443` -> `2138428369616461844`); live X search `from:8020principal MIT filter:replies` returned `0` results.
- `4` top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) kept untouched per founder decision (`HTTP 200`).

## Open questions

None.

## Accepted findings (no action planned)

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

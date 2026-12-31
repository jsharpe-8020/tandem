# Next steps: Tandem

Updated 2026-12-31 PT. Commit `3f91b86` (`813/813`) is release-installed and pushed to `origin/main`.

## Do next

1. **Fix deferred headless-Chrome review findings `#1`–`#3` after peer commits on `main` — Owner: Tandem maintainer.** Why: live peer `agy` session held uncommitted edits on `ChromeBridge.swift`, `ChromeCDPClient.swift`, `Session.swift`, and `tandem-tests/main.swift`. Scope: add instance UUID suffix to `ManagedHeadlessChrome.profileDir` (keep legacy 2-part parse in `parseProfileDirName`), add `headlessInFlight` refcount + move `stop()` outside `headlessLock` in `ChromeBridge`, and set `stillRunning = true` in `reapOrphans` when `processArgs` returns `nil` for a live `SingletonLock` PID. Repro: `debrief/repros/2026-12-31-headless-r1/run_probes.sh`.
2. **Fix review findings `#4`–`#6` — Owner: Tandem maintainer.** Why: empty `argv[0]` leaks `envp[0]` and lacks `ENOMEM` retry/`argc >= 4096` handling (`ProcessAttribution.swift:273-310`); `matchesHeadlessProfileArgs` rejects trailing `/`, `//`, and `/var` alias (`ChromeCDPClient.swift:930-947`); `Session.swift:1257,3109` (`openApp`/`closeAppSafely`) still call unfiltered `com.google.Chrome` lookup. First action: replay `debrief/repros/2026-12-31-headless-r1/run_probes.sh` after `#1`–`#3`.
3. **Restart open MCP host sessions to pick up installed `3f91b86` — Owner: Founder.** Why: `bash scripts/install.sh` updated the live binary (`tandem --cli doctor`: `overall_ready: true`, `chrome_running: true`).
4. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` is freshly regenerated (`4,281` calls, `by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Done (2026-12-31 orphan headless Chrome fix)

- Fixed `PID 27654` leak (`3f91b86`, pushed `98b611f..3f91b86`, `813/813`, installed via `scripts/install.sh`); closed Open Question #2 in `/Users/johnsharpe/work/cream-range-watch` (`d34477a`).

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

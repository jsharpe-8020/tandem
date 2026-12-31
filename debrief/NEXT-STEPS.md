# Next steps: Tandem

Updated 2026-12-31 PT. Autopilot pass (`853/853`, `PROFILES_PASS`, `SOAK_PASS`, `HEADLESS_PASS`) is release-installed and scheduled twice daily (`09:30` & `18:30` local) with daily GitHub idea scans.

## Do next

1. **Restart open MCP host sessions to pick up the latest installed binary — Owner: Founder.** Why: `bash scripts/install.sh` updated the live binary (`tandem --cli doctor`: `overall_ready: true`, `chrome_running: true`). First action: restart Antigravity/Claude/Cursor sessions hosting `tandem`.
2. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` holds `4,281` calls (`by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Done (2026-12-31 autopilot pass & scheduler)

- Decoupled `latest_rl_hints.json` insights scan from `cu_release` / `shutdownCleanup` via coalesced `hintsQueue` (`TelemetryStore.swift`, `Session.swift`).
- Fixed deferred `#10` (`network_body` 2 MiB `SpillStore` pass-through + `OutputGuard` taint metadata) and `#11` (`track_popups` preserved on `verifyExpect` failure).
- Added case-insensitive `query` filter to `cu_chrome(action: "dom_snapshot")` preserving `index` and `dom_hash` (inspired by `munim-computer-use` v0.21.0).
- Built and loaded `com.8020lab.tandem-autopilot` (`scripts/autopilot/collect_signals.py`, `scripts/autopilot/run_autopilot.sh`, `09:30` & `18:30` local, daily GitHub scan).
- Verified `make test` (`853/853`), `make bench-soak` (`orphan_count=0`), `bash scripts/install.sh`, and `tandem --cli doctor` (`overall_ready: true`).

## Done (2026-12-31 magic-scraper controls & review fixes)

- Shipped all 7 `magic-scraper`-inspired controls (`3ac9582`, `838/838`), ran fresh adversarial review (`#1`–`#12`), fixed `#1`–`#9` and `#12` in isolated worktree (`e350d2e`, `846/846`), passed `make bench-soak` (`orphan_count=0`), and installed via `scripts/install.sh`.

## Done (2026-12-31 orphan headless Chrome fix + R2 review fixes)

- Fixed `PID 27654` leak (`3f91b86`, `813/813`) and all 6 adversarial review findings (`e622e22`, `840/840`, `run_probes.sh` RED -> GREEN, installed via `scripts/install.sh`).

## Open questions

None.

## Accepted findings (no action planned)

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

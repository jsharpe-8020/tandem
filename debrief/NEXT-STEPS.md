# Next steps: Tandem

Updated 2026-12-31 PT. Commit `e350d2e` (`846/846`) is release-installed with all 7 `magic-scraper`-inspired controls and review fixes `#1`–`#9`, `#12`.

## Do next

1. **Restart open MCP host sessions to pick up installed `e350d2e` — Owner: Founder.** Why: `bash scripts/install.sh` updated the live binary (`tandem --cli doctor`: `overall_ready: true`, `chrome_running: true`). First action: restart Antigravity/Claude/Cursor sessions hosting `tandem`.
2. **Spill full `network_body` up to 2 MiB + attach taint metadata (deferred `#10`) — Owner: Next coding session.** Why: `ChromeBridge.networkBody` slices at 64 KB before `Session.swift` runs `OutputGuard.truncateIfNeeded` (48 KB), capping `read_spill` at 64 KB and omitting `content_trust`/`taint_boundary`. First action: inspect `ChromeBridge.swift` `networkBody` and `Session.swift` spill block; add a live CDP or unit check >64 KB.
3. **Preserve `track_popups` diff when `expect` fails (deferred `#11`) — Owner: Next coding session.** Why: `track_popups` runs after `verifyExpect` throws, losing `opened_tab_ids`/`opened_tabs` when a popup opens and `expect` times out. First action: move the `beforePopupTabIds` diff into a helper called in both success and `catch let predErr as CUError` paths in `Session.swift`.
4. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` holds `4,281` calls (`by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Done (2026-12-31 magic-scraper controls & review fixes)

- Shipped all 7 `magic-scraper`-inspired controls (`3ac9582`, `838/838`), ran fresh adversarial review (`#1`–`#12`), fixed `#1`–`#9` and `#12` in isolated worktree (`e350d2e`, `846/846`), passed `make bench-soak` (`orphan_count=0`), and installed via `scripts/install.sh`.

## Done (2026-12-31 orphan headless Chrome fix + R2 review fixes)

- Fixed `PID 27654` leak (`3f91b86`, `813/813`) and all 6 adversarial review findings (`e622e22`, `840/840`, `run_probes.sh` RED -> GREEN, installed via `scripts/install.sh`).

## Open questions

None.

## Accepted findings (no action planned)

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

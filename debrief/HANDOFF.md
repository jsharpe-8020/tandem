# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-31 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae`, loopback CDP (`action_seq`, downloads), `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, deferred JS `navigate`, eval `args`, `compactToolTrace` |
| Magic-scraper controls | `MCPProtocol.swift`, `ChromeBridge.swift`, `OutputGuard.swift`, `AuditLog.swift` | Strict unknown-arg validation + typo suggestions, `classifyHTMLPageStatus` / `page_status`, `settle_ms` `MutationObserver`, `track_popups` (preserved on `expect` throw), `SpillStore` (`read_spill` + SHA-256 + RFC 6901), `structured: true` hydration/microdata/tables, `network_body` 2 MiB spill + taint, `dom_snapshot` `query` filter, `downloads` magic-byte & HTML quarantine |
| Autopilot loop | `scripts/autopilot/`, `com.8020lab.tandem-autopilot.plist` | Twice-daily (`09:30`, `18:30` local) telemetry audit + daily GitHub idea scan (`collect_signals.py`, `run_autopilot.sh`), auto-commit/push/deploy when valuable; state/logs at `~/.local/share/tandem/autopilot/` |
| Attribution & installer | `Sources/TandemCore/ProcessAttribution.swift`, `Installer.swift` | `proc_pidinfo` / `LOCAL_PEERPID` attribution, `TandemSemver`, `--home`/`TANDEM_HOME` multi-agent installer (Claude Code as `tandem`, hashed backups, hardened Codex TOML & Hermes YAML, `ProcessType: Standard` LaunchAgent) |
| Daemon control & approvals | `Sources/TandemCore/DaemonServer.swift`, `ControlPlane.swift` | `ResourceLeaseTable` owner labels + `releaseAllClients()`, `ExactApprovalStore.deny(id:)`, session-free `tandem_control` (`status`, `approve`, `deny`, `release_all`) |
| Menu bar & packaging | `Sources/TandemMenuBar/`, `mac/`, `scripts/download_install.sh` | Quiet `LSUIElement` companion (60s poll, live leases, 1-click approve/deny, net savings, Doctor, opt-in updater), `Tandem.app`, `Tandem.dmg` builder, remote installer |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `install`, `uninstall`, `--profile`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve\|deny\|install\|uninstall` |
| Telemetry & energy | `TelemetryStore.swift`, `scripts/tandem_hog.py`, `benchmarks/bench_energy.py` | Sanitized `tandem-event-v1` JSONL, conservative `net_savings` (120s outlier cap, overlap dedup), `by_client`, Warm Paper `dashboard.html`, whole-tree `ps`/`top` energy & memory bench |
| Ecosystem manifests | `plugin.json`, `mcp.json`, `.claude-plugin/`, `glama.json`, `llms.txt` | Agent Plugin 1.0.0, Claude marketplace, Glama, and LLM index manifests |
| Native tests & harnesses | `Sources/tandem-tests/main.swift`, `benchmarks/mcp_soak_recovery.py`, `debrief/repros/` | 853 deterministic checks + 50-call stdio-MCP soak/headless recovery harness (`make bench-soak`); saved repro `debrief/repros/2026-12-31-headless-r1/` |

## Latest installed changes (2026-12-31 autopilot pass, `main`)

- **Async `latest_rl_hints.json` refresh (`TelemetryStore.swift`, `Session.swift`):** moved full-history `computeInsights(fromPath:)` off `writeQueue` onto a coalesced background `hintsQueue` and passed `includeHints: false` from `handleRelease` / `shutdownCleanup` so `cu_release` no longer blocks `648–1,538 ms` waiting on `events.jsonl` scanning.
- **Deferred `#10` (`ChromeBridge.swift`, `Session.swift`):** removed the premature 64 KB cap in `network_body` (default `maxBytes: nil` -> 2 MiB `defaultMaxResponseBytes` via pure `formatNetworkBodyResponse`), attached `OutputGuard` taint metadata for `chrome_network_body`, and preserved `read_spill` seeking past 64 KB.
- **Deferred `#11` (`Session.swift`):** extracted `diffOpenedPopupTabs` / `collectOpenedPopups` and populated `opened_tab_ids` / `opened_tabs` in both success and `verifyExpect` failure paths.
- **`dom_snapshot` `query` filter (`ChromeBridge.swift`, `Session.swift`, `MCPProtocol.swift`):** added case-insensitive `query` filtering after delta tracking (preserving original `index`, `dom_hash`, and skipping secret/`<REDACTED>` values), inspired by `munim-computer-use` v0.21.0.
- **Twice-daily autopilot (`scripts/autopilot/`, `~/Library/LaunchAgents/com.8020lab.tandem-autopilot.plist`):** runs at `09:30` and `18:30` local (`collect_signals.py` + `run_autopilot.sh`), scans GitHub daily, skips dirty worktrees or `NO_VALUE`, and verifies/deploys/commits/pushes automatically.

- `magic-scraper` controls (`3ac9582`) + adversarial review fixes `#1`–`#9` and `#12` (`e350d2e`, `2026-12-31`):
  fail-closed `redactSecrets` depth cap + expanded key regex + `WeakSet` cycle guard, microdata/preview
  prompt-injection scan, `hydration_preview` preserving `hydration_state: null` >16 KB, leading-dot/BOM/comment/script
  download quarantine, `classifyHTMLPageStatus` regex/ordering fixes, per-run `settle_ms` baseline reset + disconnect,
  strict RFC 6901 `SpillStore` (`/` empty key, no `01`/`+0`), non-object MCP `arguments` rejection.
  See `debrief/sessions/2026-12-31-magic-scraper-controls.md`.
- Headless Chrome review fixes `#1`–`#6` (`2026-12-31`, `e622e22`, `origin/main`): unique 8-hex `profileDir`,
  `headlessInFlight` refcount, `reapOrphans` fail-safe, `parseProcArgs2` XNU alignment, canonical temp-path matching,
  GUI Chrome filtering. See `debrief/sessions/2026-12-31-orphan-headless-chrome-fix-2.md`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261231-1152-5d87d97.zip` (`2447 KB`, `122 files`, `HEAD 5d87d97`, `--no-drive`).

## Key SHAs (`main`, `jsharpe-8020/tandem`)

- `e350d2e`: review fixes `#1`–`#9`, `#12` (`846/846` tests, installed).
- `7cd6291`: prior peer debrief commit (`origin/main` before this push).
- `e622e22`: headless Chrome review fixes `#1`–`#6` (`840/840`).
- `3ac9582`: initial 7 `magic-scraper`-inspired controls (`838/838`).
- `3f91b86`: initial orphan headless Chrome fix (`813/813`).
- `5e3b270`: round-2 debrief commit & `v3.4.0` GitHub release (`Tandem.dmg`, `2,952,921` bytes).

## Run and verify

```bash
make test                                  # Release build + 846 unit checks
TANDEM_TELEMETRY=0 .build/release/tandem-tests
make bench-soak                            # Stdio-MCP profiles, 50-call soak, live headless fixtures
bash scripts/install.sh                    # Install tandem + agy-cu + plugin files
tandem --cli doctor                        # AX, Screen, Input, detected host app/PID
tandem --cli insights --since 1d           # KPIs, net_savings, by_client
```

## Verification status (2026-12-31 PT, autopilot pass)

- `.build/release/tandem-tests`: **`853/853 passed, 0 failed`**, exit `0` (0 warnings in `TandemCore`; pre-existing `Thread.sleep` warning in `tandem-tests/main.swift:4300`).
- `benchmarks/mcp_soak_recovery.py`: **`PROFILES_PASS full=16 minimal=4`**, **`SOAK_PASS calls=50 p50=0.27ms p95=5.27ms mean=1.57ms`**, **`HEADLESS_PASS`** (`orphan_count=0`).
- `bash scripts/install.sh` + `tandem --cli doctor`: exit `0`, `overall_ready: true`, `ax_reach: "all"`, `chrome_running: true`.
- `com.8020lab.tandem-autopilot`: `plutil -lint` OK, loaded in `gui/$(id -u)` (`09:30` & `18:30` local).

## Known limits

- `4` older top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) were intentionally kept per founder decision (deleting destroys media, replies, and views).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), `serverVersion == "3.4.0"`, and `16` full / `4` minimal MCP surface (`>=70%` minimal reduction; currently `84%`).
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

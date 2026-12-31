# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-31 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae`, loopback CDP (`action_seq`, downloads), `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, deferred JS `navigate`, eval `args`, `compactToolTrace` |
| Magic-scraper controls | `MCPProtocol.swift`, `ChromeBridge.swift`, `OutputGuard.swift`, `AuditLog.swift` | Strict unknown-arg validation + typo suggestions, `classifyHTMLPageStatus` / `page_status`, `settle_ms` `MutationObserver`, `track_popups`, `SpillStore` (`read_spill` + SHA-256 + RFC 6901), `structured: true` hydration/microdata/tables, `downloads` magic-byte & HTML quarantine |
| Attribution & installer | `Sources/TandemCore/ProcessAttribution.swift`, `Installer.swift` | `proc_pidinfo` / `LOCAL_PEERPID` attribution, `TandemSemver`, `--home`/`TANDEM_HOME` multi-agent installer (Claude Code as `tandem`, hashed backups, hardened Codex TOML & Hermes YAML, `ProcessType: Standard` LaunchAgent) |
| Daemon control & approvals | `Sources/TandemCore/DaemonServer.swift`, `ControlPlane.swift` | `ResourceLeaseTable` owner labels + `releaseAllClients()`, `ExactApprovalStore.deny(id:)`, session-free `tandem_control` (`status`, `approve`, `deny`, `release_all`) |
| Menu bar & packaging | `Sources/TandemMenuBar/`, `mac/`, `scripts/download_install.sh` | Quiet `LSUIElement` companion (60s poll, live leases, 1-click approve/deny, net savings, Doctor, opt-in updater), `Tandem.app`, `Tandem.dmg` builder, remote installer |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `install`, `uninstall`, `--profile`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve\|deny\|install\|uninstall` |
| Telemetry & energy | `TelemetryStore.swift`, `scripts/tandem_hog.py`, `benchmarks/bench_energy.py` | Sanitized `tandem-event-v1` JSONL, conservative `net_savings` (120s outlier cap, overlap dedup), `by_client`, Warm Paper `dashboard.html`, whole-tree `ps`/`top` energy & memory bench |
| Ecosystem manifests | `plugin.json`, `mcp.json`, `.claude-plugin/`, `glama.json`, `llms.txt` | Agent Plugin 1.0.0, Claude marketplace, Glama, and LLM index manifests |
| Native tests & harnesses | `Sources/tandem-tests/main.swift`, `benchmarks/mcp_soak_recovery.py`, `debrief/repros/` | 846 deterministic checks + 50-call stdio-MCP soak/headless recovery harness (`make bench-soak`); saved repro `debrief/repros/2026-12-31-headless-r1/` |

## Latest installed commit (`e350d2e`, `main`)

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

## Verification status (2026-12-31 PT, `e350d2e`)

- `.build/release/tandem-tests`: **`846/846 passed, 0 failed`**, exit `0`.
- `benchmarks/mcp_soak_recovery.py`: **`PROFILES_PASS full=16 minimal=4`**, **`SOAK_PASS calls=50 p50=0.33ms p95=3.64ms mean=1.67ms`**, **`HEADLESS_PASS`** (`orphan_count=0`).
- Reviewer repros `repro_1`–`repro_4` re-run on fixed worktree: all reproduced findings (`#1`–`#9`, `#12`) passed cleanly (`ORPHAN_HEADLESS: none`).
- `bash scripts/install.sh` + `tandem --cli doctor`: exit `0`, `overall_ready: true`, `ax_reach: "all"`, `chrome_running: true`.
- Live Chrome state: GUI Chrome `PID 1271` only; `pgrep -fl "tandem-headless-"` empty (`ORPHANS_NONE`).

## Known limits

- `4` older top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) were intentionally kept per founder decision (deleting destroys media, replies, and views).
- Deferred findings `#10` (`network_body` capped at 64 KB before `SpillStore` + missing taint metadata) and `#11` (`track_popups` skipped when `expect` throws) are tracked in `NEXT-STEPS.md`.

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), `serverVersion == "3.4.0"`, and `16` full / `4` minimal MCP surface (`>=70%` minimal reduction; currently `84%`).
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

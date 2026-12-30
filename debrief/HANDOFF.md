# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-30 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae`, loopback CDP, `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, deferred JS `navigate`, eval `args`, `compactToolTrace` |
| Attribution & installer | `Sources/TandemCore/ProcessAttribution.swift`, `Installer.swift` | `proc_pidinfo` / `LOCAL_PEERPID` attribution, `TandemSemver`, `--home`/`TANDEM_HOME` multi-agent installer (Claude Code as `tandem`, hashed backups, hardened Codex TOML & Hermes YAML, `ProcessType: Standard` LaunchAgent) |
| Daemon control & approvals | `Sources/TandemCore/DaemonServer.swift`, `ControlPlane.swift` | `ResourceLeaseTable` owner labels + `releaseAllClients()`, `ExactApprovalStore.deny(id:)`, session-free `tandem_control` (`status`, `approve`, `deny`, `release_all`) |
| Menu bar & packaging | `Sources/TandemMenuBar/`, `mac/`, `scripts/download_install.sh` | Quiet `LSUIElement` companion (60s poll, live leases, 1-click approve/deny, net savings, Doctor, opt-in updater), `Tandem.app`, `Tandem.dmg` builder, remote installer |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `install`, `uninstall`, `--profile`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve\|deny\|install\|uninstall` |
| Telemetry & energy | `TelemetryStore.swift`, `scripts/tandem_hog.py`, `benchmarks/bench_energy.py` | Sanitized `tandem-event-v1` JSONL, conservative `net_savings` (120s outlier cap, overlap dedup), `by_client`, Warm Paper `dashboard.html`, whole-tree `ps`/`top` energy & memory bench |
| Ecosystem manifests | `plugin.json`, `mcp.json`, `.claude-plugin/`, `glama.json`, `llms.txt` | Agent Plugin 1.0.0, Claude marketplace, Glama, and LLM index manifests |
| Native tests & repros | `Sources/tandem-tests/main.swift`, `debrief/repros/` | 727 deterministic checks (`runV35PondInsightsTests` + all review regressions including TOML/YAML/tie rounding); parity probe uses `tempfile` |

## Key SHAs (`main`, `jsharpe-8020/tandem`, pushed to `origin/main`)

- `6668dda`: prior debrief baseline (`702/702` tests).
- `55cac37`: Pond-inspired upgrades (`ProcessAttribution`, `DaemonServer` control seam, `ExactApprovalStore.deny`, `net_savings`/`by_client`, `Installer`, `bench_energy.py`, `TandemMenuBar`, `mac/`, root manifests).
- `f65084e`: Step-2 review fixes (session-free `tandem_control`, Claude Code `tandem` name, `cli-*` `distinct_id`, hashed backups, DMG plugin copy, overlap dedup, rounding & manifest fixes).
- `9f35c10`: hardened `editCodexTOML` + `hasForeignCodexServer`, hardened `editHermesYAML`, `--home`/`TANDEM_HOME`, exact `net_seconds` component rounding, and `tempfile` parity probe.

## Run and verify

```bash
make test                                  # Release build + 727 unit checks
TANDEM_TELEMETRY=0 .build/release/tandem-tests
bash scripts/install.sh                    # Install tandem + agy-cu + plugin files
.build/release/tandem install --dry-run    # Preview multi-agent MCP wiring
python3 benchmarks/bench_energy.py --daemon-idle --seconds 4 --interval 2
bash mac/release.sh --dry-run              # Build mac/build/Tandem.app & Tandem.dmg
tandem --cli doctor                        # AX, Screen, Input, detected host app/PID
tandem --cli insights --since 1d           # KPIs, net_savings, by_client
```

## Verification status (2026-12-30 PT, `9f35c10`)

- `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: **`727/727 passed, 0 failed`**, exit `0`.
- `v35-telemetry-parity.py`: exact Swift == Python match on `kpis`, `by_client`, `net_savings.day` (`calls=2`, `tokens_saved=210`, `net_tokens=209`, `net_seconds=2.5`), and `parse_since_seconds("infh")` rejection.
- Live isolated headless Chrome 159 CDP (`port 19229`, temp profile cleaned): `doctor` returned `chrome_cdp_reachable: true`; `cu_chrome(headless_scrape)` returned `ok: true`, `title: "Example Domain"`.
- Live local `tandem install`: `ok: true`, `warnings: []` — wired Antigravity, Claude Code (`claude mcp get tandem` confirmed), Gemini CLI, VS Code, and `~/.local/bin/{tandem,agy-cu}`.
- `bench_energy.py --daemon-idle --seconds 4 --interval 2`: `cpu=0.0s`, `energy_impact_mean=0.1`, `idle_wakeups_mean=7.3`, `peak_top_mem=17.0MB`, `peak_rss=24.67MB`.
- `mac/release.sh --dry-run`: built & ad-hoc signed `mac/build/Tandem.app` and `mac/build/Tandem.dmg` (gitignored).
- `tandem_hog.py --no-sync`: `calls=4281 (native=1439, backfill=2842)`, `ok=96.1%`, `p50=413.39ms`.
- `visual-qa` on `dashboard.html` (`55cac37`): `0 finding(s) across 1 page(s)`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261230-1537-7b05a22.zip` (`2267 KB`, `110 files`, `HEAD 7b05a22`, `--no-drive`).

## Known limits

- Live Chrome held an open `NSOpenPanel` sheet (`cg_window_id: 3795`), so live-host `close_tab`/`close_window` tests return `MODAL_SHEET_OPEN` when Chrome holds the sheet.
- `mac/build/Tandem.dmg` is built locally only; no GitHub release tag published yet (`scripts/download_install.sh` requires a published release).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), and `16` full / `4` minimal MCP surface.
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

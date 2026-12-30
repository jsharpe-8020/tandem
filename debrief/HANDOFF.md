# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-30 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae`, loopback CDP, `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, deferred JS `navigate`, eval `args`, `compactToolTrace` |
| Attribution & installer | `Sources/TandemCore/ProcessAttribution.swift`, `Installer.swift` | `proc_pidinfo` / `LOCAL_PEERPID` host/harness attribution, `TandemSemver`, multi-agent installer (Antigravity, Claude Code under `tandem`, Cursor, Codex, Gemini CLI, VS Code, Windsurf, Hermes), hashed backups, `ProcessType: Standard` LaunchAgent |
| Daemon control & approvals | `Sources/TandemCore/DaemonServer.swift`, `ControlPlane.swift` | `ResourceLeaseTable` owner labels + `releaseAllClients()`, `ExactApprovalStore.deny(id:)`, session-free `tandem_control` (`status`, `approve`, `deny`, `release_all`) |
| Menu bar & packaging | `Sources/TandemMenuBar/`, `mac/`, `scripts/download_install.sh` | Quiet `LSUIElement` companion (60s poll, live leases, 1-click approve/deny, net savings, Doctor, opt-in updater), `Tandem.app`, `Tandem.dmg` builder, remote installer |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `install`, `uninstall`, `--profile`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve\|deny\|install\|uninstall` |
| Telemetry & energy | `TelemetryStore.swift`, `scripts/tandem_hog.py`, `benchmarks/bench_energy.py` | Sanitized `tandem-event-v1` JSONL, conservative `net_savings` (120s outlier cap, overlap dedup), `by_client`, Warm Paper `dashboard.html`, whole-tree `ps`/`top` energy & memory bench |
| Ecosystem manifests | `plugin.json`, `mcp.json`, `.claude-plugin/`, `glama.json`, `llms.txt` | Agent Plugin 1.0.0, Claude marketplace, Glama, and LLM index manifests |
| Native tests & repros | `Sources/tandem-tests/main.swift`, `debrief/repros/` | 724 deterministic checks (`runV35PondInsightsTests` + review regressions); deferred TOML/YAML/parity repros saved in `debrief/repros/v35-*.{swift,py}` |

## Key SHAs (`main`, `jsharpe-8020/tandem`, local ahead of `origin/main` `6668dda`)

- `6668dda`: prior debrief baseline (`702/702` tests).
- `55cac37`: Pond-inspired upgrades (`ProcessAttribution`, `DaemonServer` control seam, `ExactApprovalStore.deny`, `net_savings`/`by_client`, `Installer`, `bench_energy.py`, `TandemMenuBar`, `mac/`, root manifests).
- `f65084e`: Step-2 review fixes (session-free `tandem_control`, Claude Code `tandem` server name + `report.ok` error check, `cli-*` `distinct_id`, hashed backup names, DMG `Contents/Resources/plugin` copy, legacy overlap dedup + `ok`-gated credit in `net_savings`, Swift/Python `pct` + `infh` parity, preserve `args`/`env`, safe `agy-cu` unlink, exact harness matching + `+build` semver, `.claude-plugin/plugin.json` PATH command, removed hardcoded path).

## Run and verify

```bash
make test                                  # Release build + 724 unit checks
TANDEM_TELEMETRY=0 .build/release/tandem-tests
bash scripts/install.sh                    # Install tandem + agy-cu + plugin files
.build/release/tandem install --dry-run    # Preview multi-agent MCP wiring
python3 benchmarks/bench_energy.py --daemon-idle --seconds 4 --interval 2
bash mac/release.sh --dry-run              # Build mac/build/Tandem.app & Tandem.dmg
tandem --cli doctor                        # AX, Screen, Input, detected host app/PID
tandem --cli insights --since 1d           # KPIs, net_savings, by_client
```

## Verification status (2026-12-30 PT, HEAD `f65084e`)

- `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: **`724/724 passed, 0 failed`**, exit `0`.
- `tandem_hog.py --no-sync --json`: `total_calls=4260`, `30d_calls=4260`, `24h_net_s=3978.6`, `24h_net_tok=-201899`.
- `v35-telemetry-parity.py`: Swift and Python match on `kpis` (`total_calls=2`, `nested_script_calls=2`, `p50_ms=400`), `by_client` (`p50_ms=400`), `net_savings.day` (`calls=2`, `tokens_saved=210`, `net_tokens=209`), and `parse_since_seconds("infh")` rejection.
- `bench_energy.py --daemon-idle --seconds 4 --interval 2`: `cpu=0.0s`, `energy_impact_mean=0.0`, `idle_wakeups_mean=7.0`, `peak_top_mem=17.0MB`, `peak_rss=24.7MB`.
- `mac/release.sh --dry-run`: built & ad-hoc signed `mac/build/Tandem.app` and `mac/build/Tandem.dmg` (gitignored).
- `scripts/install.sh`: installed binary to `~/.gemini/config/plugins/computer-use/bin/tandem`; `cu_status` reported `"host": {"client_name": "antigravity", "owner_label": "Antigravity (pid 58542)"}`.
- `visual-qa` on `dashboard.html` (pre-Step-2 `55cac37`, HTML template unchanged in `f65084e`): `0 finding(s) across 1 page(s)`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261230-1528-eda00e9-dirty.zip` (`2210 KB`, `111 files`, `HEAD eda00e9`, `--no-drive`).

## Known limits

- Live Chrome currently had an open `NSOpenPanel` sheet (`cg_window_id: 3795`), causing live-host `close_tab`/`close_window` tests to return `MODAL_SHEET_OPEN` when run while Chrome held the sheet.
- Deferred edge cases in `editCodexTOML` (commented headers, dotted foreign keys, CRLF, unclosed legacy markers) and `editHermesYAML` (legacy `agy-cu`, quoted foreign keys, bare `mcp_servers:\n`, CRLF); repro saved at `debrief/repros/v35-installer-toml-yaml.swift`.
- `chrome_cdp` (`127.0.0.1:9222`) unreachable in default Chrome; CDP/async WebMCP remain unit-tested only.
- `55cac37` and `f65084e` are committed locally and not pushed to `origin/main` (no GitHub release published).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), and `16` full / `4` minimal MCP surface.
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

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
| Native tests & repros | `Sources/tandem-tests/main.swift`, `debrief/repros/` | 791 deterministic checks (v3.4.0 + radar hardening `#1`, `#2`, `#3`, `#5a`, `#7b`); parity probe uses `tempfile` & resolves repo root |

## Latest local commit (`013c7b7`, unpushed, `make install` deferred)

- Radar hardening (`2026-12-30`): `READ_ONLY_BLOCKED` mode (`Session.swift`, `MCPProtocol.swift`), financial verbs + headless card context (`Policy.swift`, `ChromeBridge.swift`), `cu_run` `leftovers` (`ActionRunner.swift`), `SafeFileSink` CWE-22 hardening (`OutputGuard.swift`, `CaptureEngine.swift`, `PlanCache.swift`, `StuckDetector.swift`, `SessionJournal.swift`, `TelemetryStore.swift`), `RESPONSE_TOO_LARGE` caps (`ChromeBridge.swift`), `source: self_check` telemetry filter (`TelemetryStore.swift`). Verified: `make test` **`791/791 passed, 0 failed`** (exit `0`). See `debrief/sessions/2026-12-30-radar-hardening.md`.

## Key SHAs (`main`, `jsharpe-8020/tandem`, pushed to `origin/main`)

- `6668dda`: prior debrief baseline (`702/702` tests).
- `55cac37`: Pond-inspired upgrades (`ProcessAttribution`, `DaemonServer` control seam, `ExactApprovalStore.deny`, `net_savings`/`by_client`, `Installer`, `bench_energy.py`, `TandemMenuBar`, `mac/`, root manifests).
- `f65084e`: Step-2 review fixes (session-free `tandem_control`, Claude Code `tandem` name, `cli-*` `distinct_id`, hashed backups, DMG plugin copy, overlap dedup, rounding & manifest fixes).
- `9f35c10`: hardened `editCodexTOML` + `hasForeignCodexServer`, hardened `editHermesYAML`, `--home`/`TANDEM_HOME`, exact `net_seconds` component rounding, and `tempfile` parity probe.
- `053f3b1`: closed external social sweep in `NEXT-STEPS.md`.
- `1f5733f`: peer commit adding `benchmarks/ledger.json` and updating `README.md` / `llms.txt`.
- `5e3b270`: round-2 debrief commit & backup zip (`176e4a7`). Tagged & published as `v3.4.0` GitHub release (`https://github.com/jsharpe-8020/tandem/releases/tag/v3.4.0`, `Tandem.dmg` `2,952,921` bytes).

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

## Verification status (2026-12-30 PT, `31d3621`)

- `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: **`751/751 passed, 0 failed`**, exit `0`.
- `v35-telemetry-parity.py`: exact Swift == Python match on `kpis`, `by_client`, `net_savings.day` (`calls=2`, `tokens_saved=210`, `net_tokens=209`, `net_seconds=2.5`), `parse_since_seconds("infh")` rejection, and clean missing-binary exit `1`.
- Round-2 reviewer repros `#1`–`#10`: all verified fixed against `.build/release/tandem` (exit `2` on invalid `--home`/`TANDEM_HOME`, `refused_foreign` / `refused` on foreign TOML/YAML, `written_no_launchd` on non-real home).
- Live local release install restored via `bash scripts/install.sh` (replacing debug build overwritten during review probe of `#1`) and verified with `tandem --cli doctor`.
- External social sweep verified via `~/work/debrief/repros/verify-social-mit-sweep-2026-12-30.py`: green `ALL_PASS` (`0`, all `8` X replies + LinkedIn `#02` Comment 1 + `4` kept top-level posts); live X search `from:8020principal MIT filter:replies` returned `0` results.
- GitHub release `v3.4.0` published: `https://github.com/jsharpe-8020/tandem/releases/tag/v3.4.0` (`Tandem.dmg` `2,952,921` bytes, `sha256:4d27dcf59ca93e1f05c1e280750eea8c53ee8eee875336e2...`); `curl -fsSIL .../releases/latest/download/Tandem.dmg` returned `HTTP/2 200`, `content-length: 2952921`.
- Live Chrome state: GUI Chrome `PID 1271` only (leaked temp headless Chrome `PID 22577` terminated).
- `bench_energy.py --daemon-idle --seconds 4 --interval 2`: `cpu=0.0s`, `energy_impact_mean=0.1`, `idle_wakeups_mean=7.3`, `peak_top_mem=17.0MB`, `peak_rss=24.67MB`.
- `mac/release.sh --dry-run`: built & ad-hoc signed `mac/build/Tandem.app` and `mac/build/Tandem.dmg` (gitignored, prior SHA `9f35c10`).
- `tandem_hog.py --no-sync`: `calls=4281 (native=1439, backfill=2842)`, `ok=96.1%`, `p50=413.39ms`.
- `visual-qa` on `dashboard.html` (`55cac37`): `0 finding(s) across 1 page(s)`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261230-1604-176e4a7.zip` (`2243 KB`, `113 files`, `HEAD 176e4a7`, `--no-drive`).

## Known limits

- `4` older top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) were intentionally kept per founder decision (deleting destroys media, replies, and views).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), and `16` full / `4` minimal MCP surface.
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

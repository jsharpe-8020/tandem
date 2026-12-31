# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-31 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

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
| Native tests & repros | `Sources/tandem-tests/main.swift`, `debrief/repros/` | 840 deterministic checks (v3.4.0 + radar hardening + `3ac9582` + headless `#1`–`#6`); saved repro `debrief/repros/2026-12-31-headless-r1/` |

## Latest pushed & installed commit (`e622e22`, `origin/main`)

- Headless Chrome review fixes `#1`–`#6` (`2026-12-31`): unique 8-hex `profileDir` suffix,
  `headlessInFlight` refcount + `extraHeadlessWorkers` + `stop()` outside `headlessLock`,
  `reapOrphans` fail-safe on `processArgs == nil`, `parseProcArgs2` XNU alignment + `ENOMEM` retry +
  `argc < 65_536`, canonical temp-path matching, and GUI Chrome filtering in `openApp`/`closeAppSafely`.
  Verified: `make test` **`840/840 passed, 0 failed`**, `run_probes.sh` RED -> GREEN,
  `scripts/install.sh`, `tandem --cli doctor`. See
  `debrief/sessions/2026-12-31-orphan-headless-chrome-fix-2.md`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261231-1147-2937592.zip` (`2429 KB`, `121 files`, `HEAD 2937592`, `--no-drive`).
- Peer commit `3ac9582` (`2026-12-31`): strict arg validation, soft-block detection, `settle_ms`, spill store, structured extraction, download verification, soak harness.
- Initial orphan headless Chrome fix (`2026-12-31`, `3f91b86`, `813/813`): see `debrief/sessions/2026-12-31-orphan-headless-chrome-fix.md`.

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

## Verification status (2026-12-31 PT, `e622e22`)

- `make test` / `.build/release/tandem-tests`: **`840/840 passed, 0 failed`**, exit `0`.
- `debrief/repros/2026-12-31-headless-r1/run_probes.sh`: all probes RED -> GREEN (`1a`, `1b`, `1c`, `2a`, `4e`, `4f`, `5d`).
- `bash scripts/install.sh` + `tandem --cli doctor`: exit `0`, `overall_ready: true`, `chrome_running: true`.
- `tandem --cli reap`: exit `0`, `ok: true`, `headless_orphans_found: 0`, `headless_dirs_removed: 0`.
- Live Chrome state: GUI Chrome `PID 1271` only; zero `/private/tmp/tandem-headless-*` dirs or `headless=new` processes.
- Prior `2026-12-30` release checks (`v3.4.0` `Tandem.dmg`, `v35-telemetry-parity.py`, `bench_energy.py`, `visual-qa`, `tandem_hog.py`) remain in `debrief/sessions/2026-12-30-installer-hardening-and-social-sweep.md`.

## Known limits

- `4` older top-level X media threads (`2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297`) were intentionally kept per founder decision (deleting destroys media, replies, and views).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot for non-Claude harnesses (`tandem` for Claude Code CLI because `"computer-use"` is reserved), and `16` full / `4` minimal MCP surface.
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

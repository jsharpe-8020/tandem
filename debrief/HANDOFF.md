# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-31 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae`, loopback CDP (`action_seq`, downloads), `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, deferred JS `navigate`, eval `args`, `compactToolTrace` |
| Magic-scraper controls | `MCPProtocol.swift`, `ChromeBridge.swift`, `OutputGuard.swift`, `AuditLog.swift` | Strict arg validation, `page_status`, `settle_ms`, `track_popups` (kept on `expect` fail), `SpillStore` (`read_spill`, RFC 6901), `structured: true`, `network_body` 2 MiB spill + taint (`ok: true`), `dom_snapshot` `query` filter (`redacted: true` safe), `downloads` quarantine |
| Attribution & installer | `ProcessAttribution.swift`, `Installer.swift` | `proc_pidinfo` / `LOCAL_PEERPID`, `--home`/`TANDEM_HOME` multi-agent installer, hashed backups, `ProcessType: Standard` LaunchAgent |
| Daemon control & menu bar | `DaemonServer.swift`, `ControlPlane.swift`, `Sources/TandemMenuBar/` | `ResourceLeaseTable`, `ExactApprovalStore`, `tandem_control`, quiet `LSUIElement` companion |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `install`, `uninstall`, `--profile`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve\|deny` |
| Telemetry & energy | `TelemetryStore.swift`, `scripts/tandem_hog.py`, `benchmarks/bench_energy.py` | Sanitized `tandem-event-v1` JSONL, coalesced async `hintsQueue` with latest-summary slot, conservative `net_savings`, Warm Paper `dashboard.html` |
| Autopilot & post scheduler | `scripts/autopilot/`, `scripts/bump_version.py`, `~/Library/LaunchAgents/com.8020lab.tandem-*.plist` | Twice-daily (`09:30`, `18:30`) log audit + daily sanitized GitHub scan + automated `Tandem.dmg` releases (`bump_version.py` + `mac/release.sh`); one-shot delayed post drafter (`19:00`, gated on `date >= 2027-01-02` & `shipped >= 2`) |
| Native tests & harnesses | `Sources/tandem-tests/main.swift`, `benchmarks/mcp_soak_recovery.py`, `debrief/repros/` | 855 deterministic checks + 50-call stdio-MCP soak/headless harness (`make bench-soak`) + autopilot unit tests (`test_autopilot.py`) |

## Latest installed commit (`ba3fab9`, `main`)

- **Initial autopilot & telemetry pass (`fa7dffe`, `853/853`):** decoupled `latest_rl_hints.json` insights scan from `cu_release` / `shutdownCleanup` (`p50=648 ms`, `max=1,538 ms` before fix), resolved deferred `#10` (`network_body` 2 MiB `SpillStore` + taint) and `#11` (`track_popups` on `expect` throw), added `dom_snapshot` `query` filter (from `munim-computer-use` v0.21.0), and installed `com.8020lab.tandem-autopilot`.
- **Adversarial review R1 fixes & delayed post drafter (`ba3fab9`, `855/855`):** closed findings `#1`–`#8`, `#10`–`#15` (`set -e` dead failure logging, sanitized `<untrusted-github-metadata>` + `Policy.swift`/`scripts/autopilot/` no-edit rule, retryable `gh` failures, `osascript` `on run argv`, `result.txt`-gated watermark, seen-only rendered cap, ISO-8601 timestamp parsing, `pendingHintsRequest` slot, `redacted: true` skip, `element_count`/`total_bytes`/error-taint accuracy, race-free `LOCK_DIR`, `--repo` + diverged-branch skip), added `test_autopilot.py`, and loaded `com.8020lab.tandem-recursive-post` (`19:00`, self-unloads after writing drafts HTML).
- See `debrief/sessions/2026-12-31-tandem-autopilot-and-telemetry-fixes.md`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261231-1538-67e9652.zip` (`2511 KB`, `127 files`, `HEAD 67e9652`, `--no-drive`).

## Key SHAs (`main`, `jsharpe-8020/tandem`)

- `ba3fab9`: R1 review fixes `#1`–`#8`, `#10`–`#15` + `run_post_draft.sh` + `test_autopilot.py` (`855/855`, installed).
- `fa7dffe`: async hints flush, `#10`, `#11`, `dom_snapshot` `query`, twice-daily autopilot (`853/853`).
- `a644e9a` / `e350d2e`: prior `magic-scraper` controls & R1 review fixes (`846/846`).
- `e622e22` / `3f91b86`: headless Chrome orphan fix + R2 review fixes (`840/840`).

## Run and verify

```bash
make test                                       # Release build + 855 unit checks
python3 scripts/autopilot/test_autopilot.py     # Autopilot + post-draft gate tests
make bench-soak                                 # Profiles, 50-call soak, headless recovery
bash scripts/install.sh && tandem --cli doctor  # Install binary + check TCC/Chrome
launchctl list | grep tandem                    # Verify both LaunchAgents
```

## Verification status (2026-12-31 PT, `ba3fab9`)

- `.build/release/tandem-tests`: **`855/855 passed, 0 failed`**, exit `0` (0 warnings in `TandemCore`; pre-existing `Thread.sleep` warning in `tandem-tests/main.swift:4300`).
- `scripts/autopilot/test_autopilot.py`: **`ALL_AUTOPILOT_TESTS_PASS`**, exit `0`.
- `benchmarks/mcp_soak_recovery.py`: **`PROFILES_PASS full=16 minimal=4`**, **`SOAK_PASS calls=50 p50=0.27ms p95=6.16ms mean=1.72ms`**, **`HEADLESS_PASS`** (`orphan_count=0`).
- `bash scripts/install.sh` + `tandem --cli doctor`: exit `0`, **`overall_ready: true`**, `ax_reach: "all"`, `chrome_running: true`.
- `plutil -lint` OK on both plists; `launchctl list` shows both loaded (`runs = 0`, first autopilot trigger `18:30 PT` on `2026-12-31`).

## Known limits

- `flush(includeHints: false)` in `cu_release` / `shutdownCleanup` makes `latest_rl_hints.json` refresh best-effort on short-lived stdio MCP exit (R1 `#9`; caught up by the next session or `tandem --cli insights`).
- Unattended `agy -p` runs use `--dangerously-skip-permissions`; GitHub descriptions are sanitized/redacted and fenced, and the prompt forbids modifying `Policy.swift` or `scripts/autopilot/`, but external metadata remains a residual prompt-injection surface until reviewed.
- No new GitHub Release `Tandem.dmg` was tagged beyond `v3.4.1` (automated releases wired via `scripts/bump_version.py` + `mac/release.sh`).
- `4` older top-level X media threads were intentionally kept per founder decision.

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot (`tandem` for Claude Code CLI), `serverVersion >= "3.4.0"` (synced across all 5 manifests via `scripts/bump_version.py`), `16`/`4` tools (`84.72%` reduction), and `serverInstructions` `< 2,048 B` (`1,542 B`) retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, JS code, typed text, or selectors.

# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-29 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/TandemCore/` + `Sources/CTandemFast/` | Tandem v3.4.0: native C/C++ fast paths (`direct_ae` Mach-port Apple Events + `cdp_cpp` strict-loopback RFC 6455 POSIX `TCP_NODELAY` WebSocket CDP), `ManagedHeadlessChrome` isolated `--headless=new` worker, CDP network-body/AX/preload helpers, native PostHog telemetry (`tandem-event-v1`, hostname-only `domain`, `0o600`, `O_NOFOLLOW`), single-pass `type_index`/`click_index`, atomic `fill_fields`, `cu.chromeWait`/`cu.chromeFill` |
| Entrypoint & CLI modes | `Sources/tandem/main.swift` | `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve <id>` |
| PostHog analytics & dashboard | `scripts/tandem_hog.py` | Pure stdlib script installed to `~/.gemini/config/plugins/computer-use/bin/` and `~/.local/share/tandem/`; backfills transcripts with secret redaction, merges native telemetry by `(session_id, ts[:19], tool_action)` + `(tool_action, timing_ms)` window fingerprint, deduplicates nested `cu_script` calls, recomputes per-source `by_source` stats for `f-source`, writes `0o600` symlink-safe `backfill_transcripts.jsonl`, `rl_digest.json`, `rl_playbook.md`, and 5-tab Warm Paper `dashboard.html` |
| Native unit test suite | `Sources/tandem-tests/main.swift` | 663 deterministic checks across v2.x–v3.4.0 + `CTandemFast` (`direct_ae` fail-closed PID, `cdp_cpp` strict-loopback rejection, CDP helper fail-closed, `ManagedHeadlessChrome` cleanup) |
| Benchmark harnesses | `benchmarks/bench_v3.mjs`, `benchmarks/run_benchmarks.mjs` | Schema, concurrent reads, daemon IPC, journal fold, OSA worker vs subprocess microbench + Calculator/TextEdit & 13 held-out fault traps |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/mcp_config.json.template`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Keeps `computer-use` slot and `cu_*` tools; installs `tandem` v3.4.0, `agy-cu -> tandem` symlink, and `tandem_hog.py` |

## Runtime artifacts (local, not committed)

- `~/.local/share/tandem/telemetry/events.jsonl` (`0o600`, `342` top-level + `354` nested native v3.4.0 events, `0` raw URLs/tokens).
- `~/.local/share/tandem/telemetry/backfill_transcripts.jsonl` (`0o600`, `3,084` raw backfilled from `51` transcripts -> `2,830` after native-wins dedup, `0` raw URLs/tokens).
- `~/.local/share/tandem/{dashboard.html,rl_digest.json,rl_playbook.md,latest_rl_hints.json}` (all `0o600`; `3,172` de-duplicated calls, `70` sessions, `96.1%` OK, `osa_fallbacks: 0`).
- Archived review repro: `debrief/repros/v34-repro-source-filter-and-phases.py`.

## Key SHAs (`main`, `jsharpe-8020/tandem`, `/Users/johnsharpe/Work/tandem`)

- `71cb3cf`: pre-session `origin/main` baseline (v3.3.0 rename debrief).
- `8a8c1a4`: `feat(v3.4)` — Tandem PostHog telemetry (`TelemetryStore.swift`, `tandem_hog.py`), CLI `insights`/`dashboard`, Round-1 RL speedups (`649/649`).
- `5e85a1b`: `fix(v3.4)` — Step-2 review fixes: `click_index` 21-pattern Policy parity + Unicode apostrophes, `tandem_hog.py` `O_NOFOLLOW`/`0o600` atomic writes, `TelemetryStore` parent-dir `chmod` guard, backfill `error_code` redaction, `(session_id, ts[:19], tool_action)` dedup, `fill_fields` `expect` verification, `ELEMENT_DISABLED` handling, CSS-escaped `upload_file` hints, CLI `--since` exit `2` & semver/fractional-second fixes (`652/652`).

## Run and verify

```bash
make test                                  # Release build + 652 native unit tests
make install                               # Install tandem v3.4.0 + agy-cu + tandem_hog.py
node benchmarks/bench_v3.mjs               # Schema, IPC, concurrency, journal, OSA microbench
tandem --cli doctor                        # Check AX, ax_reach, Screen Recording, Input Monitoring, Chrome/CDP
tandem --cli insights --since 7d           # Terminal PostHog KPIs, transitions & ranked RL backlog
tandem --cli dashboard --sync --open       # Backfill transcripts + open Warm Paper dashboard.html
```

Verification status (2026-12-29 PT, `CTandemFast` `direct_ae` + `cdp_cpp` gauntlet):
- `make test`: `663/663 passed, 0 failed` (exit `0`).
- `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: `663/663 passed, 0 failed` (exit `0`).
- `make install`: installed `tandem` v3.4.0 + `agy-cu -> tandem` + `tandem_hog.py`; `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`).
- `node benchmarks/bench_v3.mjs`: exit `0`; `16`/`4` tools (`85.6%` cut); `8/8` concurrent reads (`98.41 ms`); `daemon_ipc` `0.022 ms` p50; `journal_fold` `28.16 ms`; `chrome_tabs_osa` `101.62 ms` inproc / `99.59 ms` subprocess (`direct_ae`, ~9.3x faster than prior `946.6 ms`).
- Live signed-in Chrome (`round1_prime_direct_ae.mjs`, zero Chrome restart): `tabs` p50 **`100.05 ms`** (`direct_ae`) vs **`969.98 ms`** (`osa_worker`, **9.7x**); `eval` p50 **`32.07 ms`** / p90 `34.3 ms` (`direct_ae`) vs **`182.88 ms`** (`osa_worker`, **5.7x**); Prime Sports 16/16 detail pages resolved cleanly (`52.21 ms` p50 eval, `1229.28 ms` p50 nav).
- Isolated `--headless=new` CDP (`round2_3_cdp_report.json`): local 150-card SPA replay `cdp_cpp` `eval` p50 **`0.186 ms`** (vs Node WS `0.211 ms`), `dom_snapshot` `0.199 ms` (`6,221 B`) vs `AXTree` `13.867 ms` (`646,865 B`); live Craigslist SF Bay (`433` links, `0` CAPTCHAs) `cdp_cpp` `eval` p50 **`0.151 ms`**, `dom_snapshot` `0.342 ms` (`5,025 B`) vs `AXTree` `74.546 ms` (`6,408,226 B`), captured `sapi.craigslist.org/web/v8/postings/search/full`.
- `tandem --cli dashboard --sync`: `3,359` de-duplicated calls (`517` native, `2,842` backfill, `456` nested `cu_script` excluded), `78` sessions, `96.3%` OK, `osa_fallbacks: 0`; privacy check passed (`mode=0o600`, `0` raw URLs, `0` tokens); `visual-qa.mjs` `0 finding(s) across 1 page(s)`.
- Previous commit `7dfe895` (`v3.4.1`): telemetry & review fixes (`659/659`).
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261229-1117-23a9126.zip` (`1917 KB`, `76 files`, `HEAD 23a9126`, `--no-drive`).

## Known limits

- macOS 14+ only; `chrome_cdp_reachable: false` (CDP network-idle & async WebMCP remain unit-tested only).
- Running MCP host sessions keep the pre-fix binary until restarted.

## Decisions in force

- Keep `cu_*` MCP tool names, `computer-use` slot, and `16` full / `4` minimal surface (`fill_fields` is a `cu_chrome` action).
- Keep `serverInstructions` `< 2,048 B` (`1,514 B`) preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

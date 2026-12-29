# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-29 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/TandemCore/` + `Sources/CTandemFast/` | Tandem v3.4.0: native C/C++ fast paths (`direct_ae` Mach-port Apple Events + `cdp_cpp` strict-loopback RFC 6455 POSIX `TCP_NODELAY` WebSocket CDP), `ManagedHeadlessChrome` isolated `--headless=new` worker, CDP network-body/AX/preload helpers, native PostHog telemetry (`tandem-event-v1`, hostname-only `domain`, `0o600`, `O_NOFOLLOW`), single-pass `type_index`/`click_index`, atomic `fill_fields`, `cu.chromeWait`/`cu.chromeFill` |
| Entrypoint & CLI modes | `Sources/tandem/main.swift` | `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve <id>` |
| PostHog analytics & dashboard | `scripts/tandem_hog.py` | Pure stdlib script installed to `~/.gemini/config/plugins/computer-use/bin/` and `~/.local/share/tandem/`; backfills transcripts with secret redaction, merges native telemetry by `(session_id, ts[:19], tool_action)` + `(tool_action, timing_ms)` window fingerprint, deduplicates nested `cu_script` calls, recomputes per-source `by_source` stats for `f-source`, writes `0o600` symlink-safe `backfill_transcripts.jsonl`, `rl_digest.json`, `rl_playbook.md`, and 5-tab Warm Paper `dashboard.html` |
| Native unit test suite | `Sources/tandem-tests/main.swift` | 667 deterministic checks across v2.x–v3.4.0 + `CTandemFast`, `extractPageScript(clean:true)`, `validateTargetURL` parity, `networkResponses`/`networkBody` fail-closed, and MCP schema checks |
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

Verification status (2026-12-29 PT, Track A `headless_scrape` / `clean` / `close_tab` / F-350 gauntlet):
- `make test` & `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: **`667/667 passed, 0 failed`** (exit `0`).
- `make install`: installed `tandem` v3.4.0; `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`).
- `node benchmarks/bench_v3.mjs`: exit `0`; `16/4` tools (`85%` reduction), `8/8` concurrent reads (`108.46 ms`), `daemon_ipc` `0.028 ms` p50, `chrome_tabs_osa` `117.05 ms` inproc / `116.08 ms` subprocess (`direct_ae`).
- Live `headless_scrape` regression (`run_gauntlet_v2.mjs`): Craigslist Tacoma `backend: "cdp_cpp"`, `433` links, **`200` listings**, `cdp_transport_ms: 11.083 ms`, captured `sapi.craigslist.org/web/v8/postings/search/full`, **`0` leaked headless Chrome processes**.
- Live 12-city Sun Belt 1995–97 F-350 7.3L hunt (`run_f350_clean.mjs`): `12` metros (`2.1–8.9 ms` CDP eval, `0` CAPTCHAs), `22` unique genuine F-350 candidates after filtering cross-posted F-250 VIN spam, `20` detail pages checked, `13` verified 4x4 longbed 7.3L F-350s, **`0` leaked headless Chrome processes**.
- Live Prime Sports regression (`extract_page(clean:true)`): `extract_backend: "direct_ae"`, `45.94 ms`, `rufus_blocked: true`; surfaced remaining Amazon dark-mode `isHiddenElement` edge case (`hidden_nodes_stripped: 272`, `h1: ""`, `text: ""`) documented honestly for follow-up.
- Previous commit `c8f43e1`: `CTandemFast` (`direct_ae` + `cdp_cpp`), `663/663` tests (`tabs 969.98 ms -> 100.05 ms`, `eval 182.88 ms -> 32.07 ms`, `cdp_cpp eval 0.151–0.186 ms`).
- Previous commit `7dfe895` (`v3.4.1`): telemetry & review fixes (`659/659`).
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261229-1117-23a9126.zip` (`1917 KB`, `76 files`, `HEAD 23a9126`, `--no-drive`).

## Known limits

- macOS 14+ only; `chrome_cdp_reachable: false` (CDP network-idle & async WebMCP remain unit-tested only).
- Running MCP host sessions keep the pre-fix binary until restarted.

## Decisions in force

- Keep `cu_*` MCP tool names, `computer-use` slot, and `16` full / `4` minimal surface (`fill_fields` is a `cu_chrome` action).
- Keep `serverInstructions` `< 2,048 B` (`1,514 B`) preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-29 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/TandemCore/` (`TelemetryStore.swift` + 27 v3.3 modules) | Tandem v3.4.0: native PostHog telemetry (`tandem-event-v1`, hostname-only `domain`, `0o600`, `O_NOFOLLOW`, `in_script` + legacy overlap dedup, `gap_is_idle` finish-to-start gap, multi-release `session_summary`, `respectEnv`), native insights & RL hints, O(windows) direct `tab id` fast path, single-pass `type_index`/`click_index` (full 21-pattern Policy parity + `dialog_context`), `type_index` `fill_fields` nudge, atomic `fill_fields` batch (+ `expect`), `cu.chromeWait`/`cu.chromeFill` helpers, full `osa_exec` phase coverage, hardened `validateJavaScript`, `upload_file` candidate hints, `cu_wait` Chrome hint, full `audit.jsonl` `timing_ms` coverage |
| Entrypoint & CLI modes | `Sources/tandem/main.swift` | `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve <id>` |
| PostHog analytics & dashboard | `scripts/tandem_hog.py` | Pure stdlib script installed to `~/.gemini/config/plugins/computer-use/bin/` and `~/.local/share/tandem/`; backfills transcripts with secret redaction, merges native telemetry by `(session_id, ts[:19], tool_action)` + `(tool_action, timing_ms)` window fingerprint, deduplicates nested `cu_script` calls, recomputes per-source `by_source` stats for `f-source`, writes `0o600` symlink-safe `backfill_transcripts.jsonl`, `rl_digest.json`, `rl_playbook.md`, and 5-tab Warm Paper `dashboard.html` |
| Native unit test suite | `Sources/tandem-tests/main.swift` | 659 deterministic checks across v2.x–v3.4.0 including Step-2 review regressions and v3.4.1 telemetry/JS/helper fixes |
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

Verification status (2026-12-29 PT, v3.4.1 telemetry & review fix sweep):
- `make test`: `659/659 passed, 0 failed` (exit `0`).
- `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: `659/659 passed, 0 failed` (exit `0`).
- `make install`: installed `tandem` v3.4.0 + `agy-cu -> tandem` + `tandem_hog.py`; `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`).
- `debrief/repros/v34-repro-source-filter-and-phases.py`: `DASH_FILTER_USES_COMBINED_COUNTS: False`, `FILL_FIELDS_IN_EXPECT_ALLOWLIST: True`, `OSA_EXEC_RECORD_COUNT_IN_SESSION: 1`, `AUDIT_TIMING_MS_COUNT_IN_SESSION: 19`.
- `node benchmarks/bench_v3.mjs`: exit `0`; `16`/`4` tools (`85.6%` cut); `8/8` concurrent reads (`81.13 ms`); `daemon_ipc` `0.036 ms` p50; `journal_fold` `57.82 ms`; `chrome_tabs_osa` `inproc.ok: true` (`834.86 ms` vs `946.6 ms`, `1.13x`).
- `tandem --cli dashboard --sync`: `3,172` de-duplicated calls (`342` native, `2,830` backfill, `354` nested `cu_script` excluded), `70` sessions, `96.1%` OK, `cu_script: 27` (0 backfill duplicates); privacy check passed (`0` raw URLs, `0` tokens); `visual-qa.mjs` `0 finding(s) across 1 page(s)`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261229-1117-23a9126.zip` (`1917 KB`, `76 files`, `HEAD 23a9126`, `--no-drive`).

## Known limits

- macOS 14+ only; `chrome_cdp_reachable: false` (CDP network-idle & async WebMCP remain unit-tested only).
- Running MCP host sessions keep the pre-fix binary until restarted.

## Decisions in force

- Keep `cu_*` MCP tool names, `computer-use` slot, and `16` full / `4` minimal surface (`fill_fields` is a `cu_chrome` action).
- Keep `serverInstructions` `< 2,048 B` (`1,514 B`) preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-29 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/TandemCore/` (`TelemetryStore.swift` + 27 v3.3 modules) | Tandem v3.4.0: native PostHog telemetry (`tandem-event-v1`, hostname-only `domain`, `0o600`, `O_NOFOLLOW`), native insights & RL hints, O(windows) direct `tab id` fast path, single-pass `type_index`/`click_index` (full 21-pattern Policy parity + `dialog_context`), atomic `fill_fields` batch (+ `expect`), `upload_file` candidate hints, `cu_wait` Chrome hint, `ok:true` `audit.jsonl` `timing_ms` |
| Entrypoint & CLI modes | `Sources/tandem/main.swift` | `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve <id>` |
| PostHog analytics & dashboard | `scripts/tandem_hog.py` | Pure stdlib script installed to `~/.gemini/config/plugins/computer-use/bin/` and `~/.local/share/tandem/`; backfills transcripts with secret redaction, merges native telemetry by `(session_id, ts[:19], tool_action)`, writes `0o600` symlink-safe `backfill_transcripts.jsonl`, `rl_digest.json`, `rl_playbook.md`, and 5-tab Warm Paper `dashboard.html` |
| Native unit test suite | `Sources/tandem-tests/main.swift` | 652 deterministic checks across v2.x–v3.4.0 including Step-2 review regressions (21-pattern destructive parity, `0o755` parent preservation, negative `timing_ms` clamping, missing `ts` under `--since`) |
| Benchmark harnesses | `benchmarks/bench_v3.mjs`, `benchmarks/run_benchmarks.mjs` | Schema, concurrent reads, daemon IPC, journal fold, OSA worker vs subprocess microbench + Calculator/TextEdit & 13 held-out fault traps |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/mcp_config.json.template`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Keeps `computer-use` slot and `cu_*` tools; installs `tandem` v3.4.0, `agy-cu -> tandem` symlink, and `tandem_hog.py` |

## Runtime artifacts (local, not committed)

- `~/.local/share/tandem/telemetry/events.jsonl` (`0o600`, `147` live v3.4.0 events, `0` raw URLs/tokens).
- `~/.local/share/tandem/telemetry/backfill_transcripts.jsonl` (`0o600`, `2,925` events from `50` transcripts, `0` raw URLs/tokens).
- `~/.local/share/tandem/{dashboard.html,rl_digest.json,rl_playbook.md,latest_rl_hints.json}` (all `0o600`; `3,072` calls, `60` sessions, `96.3%` OK).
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

Verification status (2026-12-29 PT, commit `5e85a1b`):
- `make test`: `652/652 passed, 0 failed` (exit `0`, zero Swift warnings; only CLT linker search-path warnings).
- `make install`: installed `tandem` v3.4.0 + `agy-cu -> tandem` + `tandem_hog.py`; `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`), `agy-cu --cli status` (`ok: true`).
- `node benchmarks/bench_v3.mjs`: exit `0`; `16`/`4` tools (`23,705 B` → `3,408 B`, `85.6%` cut); `8/8` concurrent reads in `47.18 ms`; `daemon_ipc` `0.034 ms` p50; `journal_fold` `28.49 ms`; `chrome_tabs_osa` `inproc.ok: true` (`482.78 ms` vs `545.86 ms`, `1.13x`).
- Live v3.4.0 Chrome probe (`win_idx=3, tab_idx=2`, worst-case last tab): `cu_chrome.eval` p50 **`232.7 ms`** internal (`[266.6, 232.7, 231.3, 237.7, 214.4] ms`, `modal_check 2.7–5.0 ms`, `osa_fallbacks: 0`) vs historical `436 ms` p50 (**~47% faster**); `cu_release` `6.05 ms`.
- `tandem --cli dashboard --sync`: `3,072` calls (`147` native, `2,925` backfill), `60` sessions; privacy check passed (`0` raw URLs, `0` tokens); `visual-qa.mjs` `0 finding(s) across 1 page(s)`.
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261229-1117-23a9126.zip` (`1917 KB`, `76 files`, `HEAD 23a9126`, `--no-drive`).

## Known limits

- macOS 14+ only; `chrome_cdp_reachable: false` (CDP network-idle & async WebMCP remain unit-tested only).
- `TANDEM_TELEMETRY=0` overrides even explicit `storePath` in `TelemetryStore`, causing 5 v3.4 unit tests to fail if exported during `tandem-tests`.
- Dashboard `f-source` filter hides non-matching rows instead of recomputing per-source counts/percentiles (see `NEXT-STEPS.md`).
- Running MCP host sessions keep the pre-v3.4 binary until restarted.

## Decisions in force

- Keep `cu_*` MCP tool names, `computer-use` slot, and `16` full / `4` minimal surface (`fill_fields` is a `cu_chrome` action).
- Keep `serverInstructions` `< 2,048 B` (`1,514 B`) preserving `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

# Session 2026-12-29: Tandem v3.4.0 PostHog and Round-1 RL Speedups

Asked: mine Tandem/agy-cu history for fast vs slow calls, RL from findings, and build a local PostHog loop. Delivered: v3.4.0 (`8a8c1a4`, fixed `5e85a1b`) with `TelemetryStore.swift`, `scripts/tandem_hog.py` Warm Paper dashboard (`3,072` calls), CLI `insights`/`dashboard`, and 5 Round-1 RL speedups (`cu_chrome.eval` `436 ms` → `232.7 ms` p50). Test suite at close: `make test` (`652/652 passed, 0 failed`, exit `0`).

## State re-checked at close

| item | evidence |
|---|---|
| Installed `tandem` & `agy-cu` | `tandem --cli doctor` (`3.4.0`, `overall_ready: true`, `ax_reach: "all"`); `agy-cu --cli status` (`ok: true`) |
| PostHog files | `~/.local/share/tandem/telemetry/{events.jsonl,backfill_transcripts.jsonl}` and `{dashboard.html,rl_digest.json,rl_playbook.md,latest_rl_hints.json}` all `0o600`; `0` raw URLs/tokens |
| `bench_v3.mjs` | exit `0`; `16/4` tools (`85.6%` cut); `8/8` concurrent reads `47.18 ms`; `daemon_ipc 0.034 ms`; `inproc.ok: true` (`1.13x`) |
| Dashboard QA | `visual-qa.mjs`: `0 finding(s) across 1 page(s)` |
| Live Chrome eval | last tab `win_idx=3, tab_idx=2`: `[266.6, 232.7, 231.3, 237.7, 214.4] ms` (p50 `232.7 ms`, `osa_fallbacks: 0`); `cu_release 6.05 ms` |

## Review findings

Baseline `8a8c1a4` reviewed by fresh subagent (`cadc0d54-7aef-43fb-a110-d05eb44e365d`) in `/private/tmp/tandem-v34-review-scratch`. All 5 repros re-run before fixing.

| # | sev | where | defect | trigger | repro | triage |
|---|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:2486` | `clickIndexScript` missed 21 `Policy.swift` labels | `click_index` on those buttons | `repro_1` → `BYPASS_COUNT=21/21` | fix now |
| 2 | high | `scripts/tandem_hog.py` | Followed symlinks; `0o644` output modes | Output/tmp symlink or multi-user | `repro_3` → `OVERWRITTEN: True`, `0o644` | fix now |
| 3 | med | `TelemetryStore.swift:328` | `chmod 0o700` on arbitrary parent dir | Custom `TANDEM_TELEMETRY_PATH` | `repro_2` → `0o755 -> 0o700` | fix now |
| 4 | med | `scripts/tandem_hog.py:249` | Backfill skipped `error_code` redaction | Token in historical `error_code` | `repro_3` → `ERR_token=ghp_...` | fix now |
| 5 | med | `scripts/tandem_hog.py:394` | Dedup ignored `session_id` | Concurrent same-second calls | `repro_3` → `1 (expected 2)` | fix now |
| 6 | med | `Session.swift:4082` | `fill_fields` omitted from `expect` list | `fill_fields` with `expect` | `repro_4` → `False` | fix now |
| 7 | med | `scripts/tandem_hog.py:1143` | `f-source` uses combined stats | Filter on mixed action | `debrief/repros/v34-repro-source-filter-and-phases.py` | next step |
| 8 | med | `TelemetryStore.swift`, `main.swift`, `tandem_hog.py` | Invalid `--since` exit `0`; missing `ts` kept; negative `timing_ms`; `"3.10" < "3.4"`; dropped frac sec; `--since` overwrote outputs | Filtered CLI / corrupt lines | `repro_2` + `repro_3` | fix now |
| 9 | low | `ChromeBridge.swift` | `ELEMENT_DISABLED`→`STALE_REF`; unescaped `selector_hint` / `getAttribute` | Disabled el or `"` in attr | `repro_4` + `repro_5` | fix now |
| 10 | low | `Session.swift` | `osa_exec` only on index actions; `audit.record` lacks `timing_ms` on mutations/`cu_run`/`cu_file_pick` | Inspecting phase/audit timings | `debrief/repros/v34-repro-source-filter-and-phases.py` | next step |

Untested: 390px overflow in headless Chrome (isolation blocked live Chrome); live AppleScript coercion inside scratch. Not reachable: `.tmp.*` leak on disk-full; `fill_fields` taint gate (matches `type_index`/`click_index`).

## Fixes applied

- #1–#6, #8, #9 in `5e85a1b`: `repro_1` `0/21`; `repro_2` `0o755 -> 0o755` / `0` / `0.0` / exit `2`; `repro_3` `ERR_<REDACTED>` / `200.0ms` / `2` / all `0o600` / `v3.4+ (live)` / symlinks refused; `repro_4` escaped `selector_hint` + `expect: True`; `repro_5` `ELEMENT_DISABLED: true`; `make test` `652/652`.

## Learning folded back

- `CLAUDE.md` updated to v3.4.0 (`insights|dashboard`).
- `plugin/skills/computer-use/SKILL.md`: added v3.4.0 PostHog & fast-path rules.
- `LEARNINGS.md`: appended 4 lessons. Retro: appended to `retro-archive.md`.

## Action log

- Mined 49 transcripts (`2,763` `cu_*` calls), `4,678` audit entries, `13` journals.
- Shipped v3.4.0 PostHog + RL-1..RL-5 in `8a8c1a4` (`649/649`).
- Reviewed in isolated clone, fixed #1–#6/#8/#9 in `5e85a1b` (`652/652`), installed v3.4.0.
- Regenerated dashboard (`3,072` calls), passed `visual-qa.mjs`, archived `repro_4`, removed exact scratch dirs in `repros/`.

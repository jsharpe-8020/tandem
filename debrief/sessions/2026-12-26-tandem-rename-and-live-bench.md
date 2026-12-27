# Session log: Tandem rename and live bench closeout (2026-12-26 PT)

Repo: `/Users/johnsharpe/Work/tandem` (`jsharpe-8020/tandem`, renamed from `agy-computer-use`).
Commits covered: `55210ee`, `e51577a`, `0367962`, `e5f249d`, `333a043`.

## Summary

- Fixed two live `make bench-quick` bugs (`55210ee`): filtered macOS 27's non-AX `66×20` ScreenCaptureKit `"Window"` indicator overlay, tracked `intermediateStateChanged` (including `!stepDiff.isEmpty`) so `StuckDetector` skips false `repeat_noop` on cyclic multi-step `cu_run` batches, and added a bounded Calculator pre-reset before `t0`.
- Renamed `agy-cu` (`agy-computer-use`) to **Tandem** (`e5f249d`): moved `Sources/AgyCUCore -> TandemCore` and `Sources/agy-cu* -> tandem*`, updated `Package.swift`, `Makefile`, `scripts/install.sh`, `README.md`, `CLAUDE.md`, `docs/`, SVGs, benchmarks, GitHub repo (`gh repo rename tandem`), and local folder (`~/Work/tandem`). Kept `cu_*` tools, `computer-use` plugin slot, `agy-cu -> tandem` symlink, `TANDEM_*` -> `AGY_CU_*` env fallback, and `~/.config/tandem/policy.json` -> `~/.config/agy-cu/policy.json` fallback.
- Updated external rules/skills/drafts (`~/.gemini/GEMINI.md`, `8020lab-ops/{agy_safety_gate.py,social-demo-publishing/SKILL.md}`, `.claude/skills/{publish-x-linkedin,cal-com-settings}/SKILL.md`, and staged v3.2 drafts in `/Users/johnsharpe/work/launch-agy-cu/drafts/` — drafts only, nothing posted).

## Adversarial review (`686b6a37`, isolated `/tmp/tandem-review-rename`)

0 High, 2 Medium, 4 Low. Scratch clone checked (0 symlinks) and deleted.

| # | sev | finding | triage |
|---|---|---|---|
| 1 | medium | `shouldSkipAuxiliaryCGWindow` dropped every unmapped layer-0 CGWindow without pill size/title check, bypassing `resolveWindow` retry | Fixed in `333a043` (shared `AXEngine.isScreenCaptureIndicatorPill`) |
| 2 | medium | `x_onlyterp_v32_reply1.txt` graded `6.0` (`> 4` tweet ceiling) | Fixed (`grade=1.1` PASS) |
| 3 | low | `benchmarks/run_benchmarks.mjs:1121` printed `AGY-CU ARCADE SCOREBOARD` | Fixed in `333a043` (`TANDEM ARCADE SCOREBOARD`) |
| 4 | low | `Policy.swift:250` dangling primary `policy.json` symlink fell back instead of failing closed | Fixed in `333a043` (`Darwin.lstat` + unit test) |
| 5 | low | v3.2 drafts cite `579/579` (accurate for `b9e8e40`, vs HEAD `628/628`) and X post is 750 chars | Carried to `NEXT-STEPS.md` |
| 6 | low | `CLAUDE.md` lost CLI modes inventory line during rename | Restored in `333a043` |

## Verification (`333a043`, exit `0`)

- `make test`: `SUMMARY: 628/628 passed, 0 failed` (zero Swift compiler warnings; CLT linker warnings only).
- `node benchmarks/bench_v3.mjs`: `16`/`4` tools (`86.3%` cut), `8/8` concurrent reads (`84.62 ms`), `daemon_ipc` `0.04 ms` p50, `journal_fold` `52.32 ms`, `chrome_tabs_osa` `96.69 ms` vs `198.55 ms` (`2.05x`).
- `make bench-quick` (restored `benchmarks/results.{json,csv}` after): `tandem bench · Apple M6 · AX 5.398 ms · Calculator 9-op 215.44 ms · 13/13 traps · https://github.com/jsharpe-8020/tandem`; all 3 arms `5/5`, Calculator `val="45"`, TextEdit `clipboard_sha_intact: true`, `13/13` faults.
- `make install`: `tandem --cli status`, `tandem --cli doctor` (`overall_ready: true`), `agy-cu --cli status` symlink all `ok: true, version: "3.3.0"`; `grip-helper: none`; `approvals.json: absent`.
- External checks: `test_hooks.py` `14/14 OK`; `you_me_ratio.py`: LinkedIn `6.6`, comment1 `6.6`, X `3.8`, reply1 `1.1` (all PASS).
- Re-index: skipped (`no local context-index on macOS` for Tandem).

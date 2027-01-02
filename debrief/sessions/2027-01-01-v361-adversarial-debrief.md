# Session Log: Tandem v3.6.1 Adversarial Debrief

Date: 2027-01-01 PT · Scope: `tandem` (`8c112c0..e11a492`, tag `v3.6.1` at `9feb793`), `johnsharpe-site-upgrade` (`1026e08..e61b5ae`), `tandem-gigs` (`83cba88..8c9ba4e`), 3 `/learn` skills, `job-hunt` resumes/gates. Earlier log: `2027-01-01-v361-release-and-profiles.md` (untouched).

## Fresh Verification Before Review

- `tandem`: `bump_version.py --check` `3.6.1`, `make test` `905/905`, `test_autopilot.py` PASS, `tandem --cli doctor` (`overall_ready: true`, `ax_reach: "all"`).
- `johnsharpe-site-upgrade`: `check-footprint.mjs` exit `0`, `visual-qa.mjs` **`0 finding(s) across 2 page(s)`** (`1280`/`390` light/dark).
- `job-hunt` & `8020lab-ops`: `audit-pdfs --strict` `10/10 PASS`, `check_variants.py` `7/7`, `claim_gate.py replies` `PASS` (`367/370`), `test_hooks.py` `23/23 OK`, `test_lint_copy.py` `7/7 OK`.
- Logged-out public proof (`debrief/repros/verify_public_v361.sh`): red-run `--expect-fail-test` exit `1` (`HTTP 404`), green-run exit `0` (GitHub REST API `v3.6.1` + `Tandem.dmg`, GH bio & `tandem` pin, live site + PDF SHA `645690a9db4f8eed`, LinkedIn Article 2 scrubbed, Freelancer & PeoplePerHour `HTTP 200`).

## Adversarial Review Triage (`Gemini Neon (XHigh)`, isolated `/tmp/review-tandem-v361-20270101`)

| # | severity | file:line | defect | trigger | repro / proof | triage |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | medium | `Sources/tandem-tests/main.swift:6511-6528` | 5/7 mutations (`M3`–`M7`) survived the 3 new `v3.6.1` tests | Future edits to `userOffset`, left/top clamp, `nil` fallback, or rect inits | `2-steplight-mutation-gaps.py` (`SURVIVED_COUNT=5` -> fixed `SURVIVED_COUNT=0`) | **fixed** (`e11a492`) |
| 2 | medium | `tandem-gigs/profile-copy-pack.md:8,63,111` | Ellit bullet named `North East Medical Services` against line 8 rule; heading said `3` cards for `4` | Pasting into public freelance profiles | `5-profile-copy-pack-contradictions.py` (`ISSUE_COUNT=2` -> `ISSUE_COUNT=0`) | **fixed** (`8c9ba4e`) |
| 3 | low | `Session.swift:325`, `main.swift:4318` | 2 Swift compiler warnings vs `CLAUDE.md:2` zero-warning claim | Clean `swift build -c release` | `1-swift-compiler-warnings.sh` (`2` -> `NON_LD_WARNING_COUNT=0`) | **fixed** (`e11a492`) |
| 4 | low | `llms.txt:35`, `README.md:127`, `plugin/skills/computer-use/SKILL.md:6`, `HANDOFF.md:18` | Stale `889/889`, `v3.4.0`, and omitted `WindowRect`/`ImageRect` | Reading repo docs/skills/handoff | `4-tandem-doc-drift.py` (`DRIFT_COUNT=4` -> `0`) | **fixed** (`e11a492` + `HANDOFF.md`) |
| 5 | medium | `Sources/TandemCore/GuideHUD.swift:1318,1336,1445,1779-1793` | Pinned-only `isProgrammaticMove` single-`Bool` race under overlapping 220 ms animations | Rapid Skip/Prev/Collapse or `Done` mid-move | Pinned source inspection | **next-step** |
| 6 | medium | `Sources/TandemCore/GuideHUD.swift:466-481,1735-1768` | Dual-monitor `render()` picks first intersecting screen and clamps dragged card back to Display 1 | Drag card to Display 2 or straddle border | `debrief/repros/3-projector-edge-cases.py` | **next-step** |

## Post-Fix Verification & Hygiene

- `tandem` (`e11a492`, installed locally): `make test` **`909/909 passed, 0 failed`**, `NON_LD_WARNING_COUNT=0`, `test_autopilot.py` PASS, `tandem --cli doctor` `3.6.1` `overall_ready: true`. Mutation replay `2-steplight-mutation-gaps.py` on fixed scratch copy: **`SURVIVED_COUNT=0`** (`M1`–`M7` all CAUGHT).
- `tandem-gigs` (`8c9ba4e`, no git remote): `5-profile-copy-pack-contradictions.py` **`ISSUE_COUNT=0`**.
- Note: GitHub tag `v3.6.1` stays at `9feb793` (no silent re-tag); bundle `e11a492` + `#5`/`#6` into `v3.6.2`.
- Scratch cleaned after `find -type l` confirmed only SwiftPM's `.build/release` symlink.

## Proof receipts

- **Mutation testing:** strengthened `v3.6.1` Steplight/coordinate tests closed **`5/7` -> `0/7`** surviving mutants (`905/905` -> **`909/909`**).
- **Compiler hygiene:** eliminated **`2` -> `0`** non-linker Swift compiler warnings (`Session.swift:325`, `main.swift:4318`).
- **Live & visual parity:** `verify_public_v361.sh` red-run `1` / green-run `0`; `visual-qa.mjs` **`0` findings** across `1280`/`390` light/dark; `profile-copy-pack.md` privacy/count checks **`2` -> `0`** issues.

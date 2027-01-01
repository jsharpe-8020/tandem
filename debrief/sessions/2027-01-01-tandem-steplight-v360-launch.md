# Session Log — 2027-01-01 Tandem Steplight v3.6.0 Launch & R1 Review

Cross-repo debrief. Sibling log: `/Users/johnsharpe/work/johnsharpe-site-upgrade/debrief/sessions/2027-01-01-steplight-card-and-resumes.md`.

## Scope & Evidence

- **Tandem Steplight (`aa2da60..07de7a1`, tag `v3.6.0`):** `GuideHUD.swift`, `docs/STEPLIGHT.md`, `README.md`, GitHub Release `v3.6.0` `Tandem.dmg` (`3,325,914 B`).
- **Social pack (`8/8` live):** `/Users/johnsharpe/Work/uipath-steplight-demo/PUBLISHED.md` — X video post (`2139076931924664535`), reply (`2139077091949949220`), X Article 1 (`2139081034541269482`), X Article 2 (`2139081162664685641`), LinkedIn post + comment (`urn:li:activity:7544844070016339968`), LinkedIn Articles 1 & 2 (`...-oarfc`, `...-fyy9c`). Both X Articles verified on `https://x.com/8020principal`.
- **Guards (`8020lab-ops` + `tone-check.mjs`):** `"MIT"` and `"spine"` enforced across Python hook, C++20 `8020-hooks`, `lint_copy.py`, and `tone-check.mjs`.
- **Portfolio & resumes:** `johnsharpe-site-upgrade` (`2b0194c`, `b9160a6`, deploy `d61ed3f5`), `job-hunt` (`CLAIMS.md`, 10 active `.docx`/`.pdf` resumes, `profile-updates.md` `0aafcce`), `tandem-gigs/profile-copy-pack.md` (`83cba88`).

## Adversarial Review (Isolated `Gemini Neon (XHigh)`, `/tmp/review-tandem-v360-20270101`, `0` symlinks, deleted)

| # | sev | file | defect | triage | fix commit / verification |
|---|---|---|---|---|---|
| 1 | high | `GuideHUD.swift:627` | `shouldSkipJS` missed login/2FA/password/OAuth tabs | fixed | `5779044` (8/8 auth tests PASS) |
| 2 | high | `GuideHUD.swift:71,2472,2487` | `url_leaves` false-advanced on `<RESTRICTED>`; misattributed `user_done` | fixed | `5779044` (fail-closed + `.autoExpect`) |
| 3 | high | `Session.swift:542,322` | `cu_guide(start, wait:true)` deadlocked `stop`/`status` on `mutationGate` | fixed | `5779044` (`stop=0ms total=122ms`) |
| 4 | med | `README.md`, `STEPLIGHT.md`, `MCPProtocol.swift` | Broken README snippet; `target_label`/macOS fields misdocumented | fixed | `5779044` (aligned to actual behavior) |
| 5 | med | `llms.txt`, `bench-*.svg`, site `case-studies/*.html` | Residual `"MIT"` in public copy/assets | fixed | `5779044` + `b9160a6` (`0` hits) |
| 6 | med | `lint_copy.py`, `tone-check.mjs` | `--mode launch` lacked bans; backticks bypassed `tone-check` | fixed | `test_lint_copy` `7/7`, `tone-check` `5/5` |
| 7 | med | `agy_safety_gate.py`, `agy_hooks.cpp` | False denies on `--to @mit.edu`, `@spine.org`, `/tmp/mit/` paths | fixed | `test_hooks` `23/23` (Py+C++ parity) |
| 8 | low | `site/resume.html:214` + PDF | Stale `727/727` paired with `v3.6.0` | fixed | Updated to `902/902` + 1-page PDF |

Unreachable / accepted: `GuideHUD.swift` window-drag Y-axis sign inversion (requires live AppKit drag events); underscore tokens (`MIT_license`) in `\b` regexes.

## Verification Receipts (Post-Fix)

- `tandem`: `make test` **`902/902 passed, 0 failed`**, `test_autopilot.py` **`ALL_AUTOPILOT_TESTS_PASS`**, `install.sh` + `tandem --cli doctor` (`version: 3.6.0`, `overall_ready: true`, `ax_reach: "all"`), `0` `"MIT"` hits in docs/SVGs.
- Guards: `test_hooks.py` **`23/23 OK`**, `test_lint_copy.py` **`7/7 OK`**, `tone-check.mjs` **`5/5 OK`**.
- `job-hunt`: `audit-pdfs --strict` **`10/10 PASS`** (`pg=2`, `nonAS=0`, `order=1.000`), `check_variants.py` **`7/7`**, `claim_gate.py replies` **`PASS`** (`367`/`370`).
- `johnsharpe-site-upgrade`: `check-footprint.mjs` PASS, `visual-qa.mjs` `0 finding(s)`, `curl` HTTP `200` on site/assets/3 LinkedIn URLs/GitHub `v3.6.0`/`docs/STEPLIGHT.md` (`/resume.html` `307` -> `/resume/`).

## Proof receipts

- **Privacy & deadlock hardening:** 8/8 auth/2FA/OAuth test cases moved from JS-injected (`shouldSkipJS=false`) to strict zero-JS (`true`), redacted `<RESTRICTED>` `url_leaves` stopped false-advancing at 550 ms, and concurrent `cu_guide(stop)` dropped from `1,349 ms` blocked to **`0 ms`** (`122 ms` total).
- **Test coverage:** Tandem native suite grew from `855/855` (v3.4.1) to **`902/902`** passing checks (0 failed) after Steplight + R1 regressions.
- **Launch & guard parity:** `8/8` social posts/articles live across X and LinkedIn; `10/10` active resumes updated pure-ASCII and passed strict ATS audit; `0` residual `"MIT"` hits across public HTML/SVGs/docs.

## Action Log

- Track A: published both staged X Articles via visible ephemeral Chrome window + real Title keystrokes, verified both on `x.com/8020principal`, updated `PUBLISHED.md` (`8/8`).
- Track B: added `build-steplight.jpg` + Row 2 card + `benchmarks.json` + `resume.html`/PDF (`2b0194c`, deployed `0d00249c`), passed `visual-qa` (`0` findings).
- Track C: updated `CLAIMS.md`, backed up 20 resume files, updated 10 `.docx`/`.pdf` resumes, updated `profile-copy-pack.md` (`83cba88`), staged `profile-updates.md` (`0aafcce`).
- Debrief: ran `Gemini Neon (XHigh)` isolated review, fixed all 8 findings (`5779044`, guard fixes, `b9160a6`), cleaned scratch (`0` symlinks), linted and backed up both repos.

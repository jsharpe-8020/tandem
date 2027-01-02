# Hand-off: Tandem (formerly agy-computer-use)

Updated 2027-01-01 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.6.1: `direct_ae`, loopback CDP, `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, `GuideHUD.swift` |
| Tandem Steplight | `Sources/TandemCore/GuideHUD.swift`, `docs/STEPLIGHT.md`, `README.md` | Click-through Target Ring & Warm Paper Step Card (`cu_guide`, `tandem --cli steplight --spec <json>`, `--steplight`); Y-axis drag sign fix (`v3.6.1`), zero-JS privacy on billing/auth/2FA/OAuth tabs, fail-closed redacted URL checks, concurrent `cu_guide` dispatch |
| Attribution & installer | `ProcessAttribution.swift`, `Installer.swift`, `scripts/download_install.sh` | `proc_pidinfo`, multi-agent installer, hashed backups, release DMG installer |
| Daemon control & CLI | `DaemonServer.swift`, `Sources/tandem/main.swift` | `ResourceLeaseTable`, `ExactApprovalStore`, `--cli status\|doctor\|steplight\|insights\|dashboard\|approvals` |
| Telemetry & autopilot | `TelemetryStore.swift`, `scripts/autopilot/` | Sanitized `tandem-event-v1` JSONL, async `hintsQueue`, twice-daily LaunchAgent (`com.8020lab.tandem-autopilot`), delayed post drafter (`com.8020lab.tandem-recursive-post`) |
| Native tests & harnesses | `Sources/tandem-tests/main.swift`, `benchmarks/mcp_soak_recovery.py` | **909 deterministic checks** (includes 13 R1 + 7 `v3.6.1`/mutation Steplight checks) + soak/headless recovery + autopilot tests |

## Latest installed commit (`e11a492`, `main`) · Tagged release `v3.6.1` (`9feb793`)

- **`v3.6.1` release (`9feb793`):** fixes Steplight Step Card Y-axis drag sign inversion (`appKitAnchorTopLeft` / `anchoredPillFrame`), exposes `public init` on `GlobalRect`, `WindowRect`, and `ImageRect`, adds 3 regression tests (`905/905`), and ships R1 hardening (`5779044`). Live GitHub Release: `https://github.com/jsharpe-8020/tandem/releases/tag/v3.6.1` (`Tandem.dmg`, `3,328,779 B`, `sha256:78485aaa671057d573be29f743076bc6be1559f9e4854aeb900e2e285098d2d1`).
- **Debrief hardening (`e11a492`, `909/909`):** kills all 5 surviving Steplight/coordinate mutants (`SURVIVED_COUNT=0`), removes 2 Swift compiler warnings (`Session.swift:325`, `main.swift:4318`), and aligns `llms.txt`, `README.md`, and bundled `SKILL.md`.
- **Logs & probes:** `debrief/sessions/2027-01-01-tandem-steplight-v360-launch.md`, `2027-01-01-v361-release-and-profiles.md`, `2027-01-01-v361-adversarial-debrief.md`, `debrief/repros/verify_public_v361.sh`, `debrief/repros/3-projector-edge-cases.py`.

## Sibling deliverables (`2027-01-01`)

- **Live social launch pack (`8/8`):** `/Users/johnsharpe/Work/uipath-steplight-demo/PUBLISHED.md` (Article 2 `...-fyy9c` `"spine"` scrubbed live; stray X draft `2139077176767184896` deleted).
- **Portfolio site:** `/Users/johnsharpe/work/johnsharpe-site-upgrade` (`eed5ecc`, live `c4194ff2-8302-4c9c-88b0-d790b04a83fc`) — synced to `v3.6.1` / `905/905`, 1-page `John-Sharpe-Summary.pdf` (`sha=645690a9db4f8eed`).
- **Hooks, skills & copy guards:** `8020lab-ops` + `tone-check.mjs` (`"MIT"` + `"spine"` enforced); 3 `/learn` skills applied (`publish-x-linkedin`, `feature-map-scout`, `feature-map-8020lab`).
- **Resumes & profiles:** `job-hunt` (`CLAIMS.md` + 10 `.docx`/`.pdf` resumes at `v3.6.1`/`905`, `10/10 PASS`), `tandem-gigs` (`8c9ba4e`, Ellit privacy fix + 4-card heading), GitHub bio/`tandem` pin live, LinkedIn About/Featured/Projects live (`0` Present), Freelancer.com & PeoplePerHour (`Portfolio (1)`) live.

## Run and verify

```bash
make test && python3 scripts/autopilot/test_autopilot.py
bash scripts/install.sh && tandem --cli doctor
```

## Verification status (2027-01-01 PT, `e11a492`)

- `.build/release/tandem-tests`: **`909/909 passed, 0 failed`**, exit `0`, **`NON_LD_WARNING_COUNT=0`**, mutation replay **`SURVIVED_COUNT=0`** (`M1`–`M7`).
- `scripts/autopilot/test_autopilot.py`: **`ALL_AUTOPILOT_TESTS_PASS`**, exit `0`.
- `tandem --cli doctor`: exit `0`, **`version: "3.6.1"`**, **`overall_ready: true`**, `ax_reach: "all"`.
- Hooks & linters: `test_hooks.py` **`23/23 OK`**, `test_lint_copy.py` **`7/7 OK`**, `tone-check.mjs` **`5/5`**.
- `johnsharpe-site-upgrade`: `check-footprint.mjs` PASS, `visual-qa.mjs` **`0` findings**; `verify_public_v361.sh` red `1` / green `0` (PDF SHA `645690a9db4f8eed`).
- `job-hunt`: `audit-pdfs --strict` **`10/10 PASS`**, `check_variants.py` **`7/7`**, `claim_gate.py replies` **`PASS`**.
- Backup zip: run after debrief commit (see session log).

## Known limits

- **`#5` & `#6` deferred to `v3.6.2`:** `GuideHUD.swift` single-`Bool` `isProgrammaticMove` animation race (`1318,1336,1445,1779-1793`) and dual-monitor first-intersecting display selection / drag snap-back (`466-481,1735-1768`, repro `debrief/repros/3-projector-edge-cases.py`).
- **Upwork & Contra:** Upwork Add Portfolio modal hung at `Next: Thumbnail` upload spinner; Contra `Add work` form rejected 192-char Summary and synthetic `combobox "Skills"` input. Finish those 2 cards manually in browser.
- **Autopilot launchd TCC:** `2026-12-31 18:30` launchd run logged `ax=false`, `screen_recording=false`; `2027-01-01 09:30` logged `dirty_worktree_skip`.
- Pre-existing R1 `#9` best-effort `latest_rl_hints.json` on short stdio exit remains as documented.

## Decisions in force

- Never say `"MIT"` (use `"open source"`) or `"spine"`/`"spines"` as a metaphor in public copy/demos/outreach (enforced in `8020-hooks`, `lint_copy.py`, and `tone-check.mjs`).
- Keep `cu_*` tool names, `17` full / `4` minimal MCP tools, `serverInstructions < 2,048 B`, and hostname-only `domain` in telemetry.

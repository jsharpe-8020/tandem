# Hand-off: Tandem (formerly agy-computer-use)

Updated 2027-01-01 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.6.0: `direct_ae`, loopback CDP, `ManagedHeadlessChrome`, `send_to_back`, `liveFrontmostApp()`, `GuideHUD.swift` |
| Tandem Steplight | `Sources/TandemCore/GuideHUD.swift`, `docs/STEPLIGHT.md`, `README.md` | Click-through Target Ring & Warm Paper Step Card (`cu_guide`, `tandem --cli steplight --spec <json>`, `--steplight`); strict zero-JS privacy on billing/auth/2FA/OAuth tabs; fail-closed redacted URL checks; concurrent `cu_guide` dispatch |
| Attribution & installer | `ProcessAttribution.swift`, `Installer.swift`, `scripts/download_install.sh` | `proc_pidinfo`, multi-agent installer, hashed backups, release DMG installer |
| Daemon control & CLI | `DaemonServer.swift`, `Sources/tandem/main.swift` | `ResourceLeaseTable`, `ExactApprovalStore`, `--cli status\|doctor\|steplight\|insights\|dashboard\|approvals` |
| Telemetry & autopilot | `TelemetryStore.swift`, `scripts/autopilot/` | Sanitized `tandem-event-v1` JSONL, async `hintsQueue`, twice-daily LaunchAgent (`com.8020lab.tandem-autopilot`), delayed post drafter (`com.8020lab.tandem-recursive-post`) |
| Native tests & harnesses | `Sources/tandem-tests/main.swift`, `benchmarks/mcp_soak_recovery.py` | **902 deterministic checks** (includes 13 R1 Steplight regression tests) + soak/headless recovery + autopilot tests |

## Latest installed commit (`5779044`, `main`)

- **`v3.6.0` tag (`aa2da60`) + docs (`047525d`, `07de7a1`):** shipped Tandem Steplight (`cu_guide` / `tandem --cli steplight`), `Tandem.dmg` GitHub Release (`3,325,914 B`, SHA-256 `835bf71ee12643c7`), `docs/STEPLIGHT.md`, and 3 starter prompt patterns in `README.md`.
- **R1 adversarial review fixes (`5779044`, `902/902`):** closed all 8 reviewer findings across `tandem`, `8020lab-ops`/`tone-check.mjs`, and `johnsharpe-site-upgrade` — expanded `GuidePolicy.shouldSkipJS` to block login/2FA/password/OAuth tabs, failed closed on redacted `<RESTRICTED>`/`<REDACTED>` URLs and fixed `.autoExpect` attribution, made `cu_guide` concurrent-eligible (+ `requestCancel()` stops `guideManager`) eliminating `wait:true` deadlock, aligned `README.md`/`docs/STEPLIGHT.md`/`MCPProtocol.swift`, and removed residual `"MIT"` from `llms.txt` and both `bench-*.svg` hero graphics.
- See `debrief/sessions/2027-01-01-tandem-steplight-v360-launch.md`.

## Sibling deliverables (`2027-01-01`)

- **Live social launch pack (`8/8`):** `/Users/johnsharpe/Work/uipath-steplight-demo/PUBLISHED.md` (X video post, reply, X Articles 1 & 2, LinkedIn video post, comment, LinkedIn Articles 1 & 2; `uipath-steplight-launch-cut.mp4` retained at `11 MB`).
- **Portfolio site:** `/Users/johnsharpe/work/johnsharpe-site-upgrade` (`2b0194c` + R1 fix) — Tandem Steplight Row 2 card (`assets/build-steplight.jpg`), `resume.html` + 1-page `John-Sharpe-Summary.pdf`, zero `"MIT"` across live HTML/case-studies/JSON/feeds.
- **Hooks & copy guards:** `/Users/johnsharpe/work/.agents/plugins/8020lab-ops` (`hooks/bin/8020-hooks`, `agy_safety_gate.py`, `lint_copy.py`) + `~/.claude/skills/tone-of-voice/scripts/tone-check.mjs` (`"MIT"` + `"spine"` enforced across all modes including `--mode launch` and inline backticks, without false-positiving on `--to`/`--body-file`).
- **Resumes & profiles:** `/Users/johnsharpe/work/job-hunt` (`CLAIMS.md`, 10 active `.docx`/`.pdf` resumes updated pure-ASCII with backup at `resume/_archive/2027-01-01-pre-steplight/`, staged `debrief/profile-refresh-2027-01-01/profile-updates.md` `0aafcce`) and `/Users/johnsharpe/work/tandem-gigs/profile-copy-pack.md` (`83cba88`).

## Run and verify

```bash
make test && python3 scripts/autopilot/test_autopilot.py
bash scripts/install.sh && tandem --cli doctor
```

## Verification status (2027-01-01 PT, `5779044`)

- `.build/release/tandem-tests`: **`902/902 passed, 0 failed`**, exit `0` (`stop=0ms total=122ms` concurrent `cu_guide` regression).
- `scripts/autopilot/test_autopilot.py`: **`ALL_AUTOPILOT_TESTS_PASS`**, exit `0`.
- `tandem --cli doctor`: exit `0`, **`version: "3.6.0"`**, **`overall_ready: true`**, `ax_reach: "all"`.
- Hooks & linters: `test_hooks.py` **`23/23 OK`**, `test_lint_copy.py` **`7/7 OK`**, `tone-check.mjs` **`5/5`**.
- `johnsharpe-site-upgrade`: `check-footprint.mjs` PASS; `job-hunt`: `audit-pdfs --strict` **`10/10 PASS`**, `check_variants.py` **`7/7`**, `claim_gate.py replies` **`PASS`**.
- Public URLs: `200` on site, assets, 3 LinkedIn URLs, GitHub `v3.6.0`, `docs/STEPLIGHT.md`; both X Articles verified visible on `https://x.com/8020principal`.
- Backup zip: run after debrief commit (see session log).

## Known limits

- Live GitHub Release `v3.6.0` `Tandem.dmg` points to `aa2da60`; R1 security/deadlock fixes (`5779044`) are installed locally and pushed on `main` pending a `v3.6.1` release tag.
- Live LinkedIn Article 2 (`...-fyy9c`) was published before the `"spine"` blacklist; left untouched pending explicit founder approval.
- External live profiles (LinkedIn, Upwork, Freelancer, PeoplePerHour, Contra, GitHub pin/bio) are staged locally, not mutated.
- Pre-existing R1 `#9` best-effort `latest_rl_hints.json` on short stdio exit and `agy -p` residual metadata surface remain as documented.

## Decisions in force

- Never say `"MIT"` (use `"open source"`) or `"spine"`/`"spines"` as a metaphor in public copy/demos/outreach (enforced in `8020-hooks`, `lint_copy.py`, and `tone-check.mjs`).
- Keep `cu_*` tool names, `17` full / `4` minimal MCP tools, `serverInstructions < 2,048 B`, and hostname-only `domain` in telemetry.

# Session log: 2026-12-26 — agy-cu v3.2.0 OnlyTerp Controls & Social Pack

Repo: `/Users/johnsharpe/work/agy-computer-use` (`f6e73f8..b9e8e40`, branch `main`, unpushed).
External artifacts: `/Users/johnsharpe/work/launch-agy-cu/drafts/` (drafts only, nothing posted).

## Asks and decisions

1. Surveyed OnlyTerp's GitHub repos (`TerpPilot`, `gpuview`, `toolrush`, `oh-my-mythos`, `agy-connect`) against `agy-cu` v3.1.0; selected 5 high-value controls (`AXTrustReach`, `GripGuard`, context-aware destructive/vault/exfil guards, `MutationOutcome`, `SCStreamFrameInfo.dirtyRects` + `dirty_crops`) and implemented `v3.2.0` (`d6cce19`).
2. Executed `/session-debrief` with an isolated fresh Adversarial Code Reviewer (`60db72d9`, clone `/private/tmp/agy-cu-v32-review`, 1 symlink `.build/release`, scanned and deleted cleanly after saving repro to `debrief/repros/verify-v32-onlyterp-review.sh`).
3. Created v3.2.0 OnlyTerp-only LinkedIn + X drafts (scoped strictly to the 5 new fixes and OnlyTerp sources), a fresh front-three-quarter `1344×756` car hero PNG (`agy_cu_racecar_v32_onlyterp.png`, typo-free at high res), and a 16-name brainstorm (`naming_brainstorm.md`; top 3: `Axle`, `Pitlane`, `Tandem`). Ran a fresh `flash` Zero-Context Reader (`fafc82c4`) and applied its de-jargon fixes (`active capture-stream frames`, `dead clicks`, `forward-delete aliases`, `idle-desktop speed benchmark`).

## Review findings and triage

Every finding reproduced independently via `bash /private/tmp/agy-cu-v32-review/repros/verify_findings.sh /private/tmp/agy-cu-v32-review`:

| sev | location | defect | action |
|---|---|---|---|
| high | `AXEngine.swift:1452-1467` | `dialogContextText` split `pathTag` on `"/"` instead of `"."`; masked by fake test paths (`F1a` truncation bypass, `F1b` benign FP, `F1c` sibling leak) | **fix now** (`b9e8e40`): scope to nearest enclosing `AXSheet`/`AXDialog` ancestor + separator-aware prefix |
| high | `Policy.swift:462`, `ChromeBridge.swift:2665,3183` | `chromeSensitiveSignals` split-brain (`www.1password.com` blocked; 7 new vault hosts/titles missed before JS ran) | **fix now** (`b9e8e40`): parity signals + exact public-host exemptions in AppleScript prechecks |
| high | `Policy.swift:729` | `normalizeKeyComboAliases` stripped spaces only; `"cmd\t+\tdelete"` and `"cmd\n+\tq"` bypassed policy while `KeyMap.parseCombo` executed | **fix now** (`b9e8e40`): `.filter { !$0.isWhitespace }` |
| med | `Policy.swift:852,911`, `Session.swift:3029` | Un-excluded `YYYYMMDD`/cross-tab IDs caused nav FPs (`F5a`); dead `token.count == 4` check; missed `0x` hex, subdomains, prefixed base64 (`F5b`) | **fix now** (`b9e8e40`): skip `YYYYMMDD`, replace secrets on `extract_page`, check host labels + `0x` hex + split base64 tokens |
| med | `Policy.swift:508,586` | `bitwarden.com/pricing` suppressed `"1password"` in titles (`F2c`) | **fix now** (`b9e8e40`): vendor-scoped `publicPasswordManagerVendor(_:)` |
| low | `AXEngine.swift:1435` | Bare `401`/`403`/`404` flagged `/issues/404` as `redirected_sensitive` (`F6`) | **fix now** (`b9e8e40`): require query/path error context |
| low | `README.md:105`, `CLAUDE.md:2` | Stale `504/504` and `v3.1.0` strings | **fix now** (`b9e8e40`): updated to `579/579`, `v3.2.0`, `--grip-helper` |

Considered / trade-off: `Click to Delete`, `Go Delete`, `Save & Post`, `Proceed to Buy` skipped by `firstWordActionRegex` to avoid benign phrase FPs (logged in `NEXT-STEPS.md` for founder decision). `F4a`/`F4b` real `SIGKILL` EOF recovery held (`fds=[0,1,2,3] data='+k55\n'`).

## Verification proof

- `make test` (`b9e8e40`): exit `0`, `579/579 passed, 0 failed`, zero Swift warnings (`osacompile` compiled all AppleScripts).
- `make install`: installed v3.2.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` `ok: true, version: "3.2.0", ax: true, ax_reach: "all", screen_recording: true, tier: "ax+vision+capture"`.
- `node benchmarks/bench_v3.mjs`: exit `0`; schema `21,794 B -> 2,836 B (87% cut)`, `8/8` concurrent reads `44.7 ms`, daemon IPC p50 `0.037 ms`, 200-event journal `53.64 ms`, warm OSA `166.6 ms` vs subprocess `265.57 ms` (`1.59x`).
- Process/store check: zero stray `grip-helper` processes; `~/.cache/agy-cu/approvals.json` absent post-test.
- Copy graders: `linkedin_onlyterp_v32.txt` `You:Me=14.00, grade=6.4, tone-check 0 hits, lint_copy PASS`; `x_onlyterp_v32.txt` `You:Me=3.00, grade=3.8, tone-check 0 hits, lint_copy PASS`.
- Context-index (step 5b): skipped (no local context-index on macOS).

# Next steps: Tandem

Updated 2027-01-01 PT. `e11a492` (`909/909`, `0` Swift warnings) is installed locally and pushed to `main`; GitHub Release `v3.6.1` points to `9feb793` (`905/905`).

## Do next

1. **Finish Upwork & Contra `Tandem Steplight` portfolio cards — Owner: Founder (~4 min).** Why: Upwork's `Next: Thumbnail` upload spinner hung (`blob:` preview), and Contra's `Add work` form rejected a 192-char Summary and synthetic `combobox "Skills"` input. First action: paste updated copy from `tandem-gigs/profile-copy-pack.md` (`8c9ba4e`, Ellit privacy fix included) and upload `johnsharpe-site-upgrade/assets/build-steplight.jpg` (keep Contra summary under ~140 chars).
2. **Fix `GuideHUD.swift` `#5` & `#6` and cut `v3.6.2` — Owner: Next Tandem session (~15 min).** Why: `#5` single-`Bool` `isProgrammaticMove` can corrupt `userOffsetFromAnchor` on overlapping 220 ms animations (`GuideHUD.swift:1318,1336,1445,1779-1793`); `#6` dual-monitor `render()` snaps dragged cards back to Display 1 (`466-481,1735-1768`, repro `debrief/repros/3-projector-edge-cases.py`). First action: replace `isProgrammaticMove` with a generation counter, pick display by largest overlap area, then bundle with `e11a492` into `v3.6.2` (and sync site/resumes from `905` to the new test count).
3. **Restart open MCP host sessions & check `autopilot` TCC — Owner: Founder (~2 min).** Why: loads `e11a492` into live sessions; `history.jsonl` showed `ax=false`/`screen_recording=false` on `2026-12-31 18:30` launchd run and `dirty_worktree_skip` on `2027-01-01 09:30`. First action: restart Antigravity/Cursor/Claude hosts and decide whether to grant TCC to the launchd runner host.

## Done (`2027-01-01`)

- Released **Tandem `v3.6.1`** (`9feb793`, `905/905`, `Tandem.dmg` on GitHub) and applied adversarial debrief fixes **`e11a492`** (`909/909`, `SURVIVED_COUNT=0`, `0` Swift warnings, synced `llms.txt`/`README.md`/`SKILL.md`).
- Fixed `tandem-gigs/profile-copy-pack.md` (`8c9ba4e`, removed unlisted Ellit client name & corrected `4`-card heading).
- Synced **`johnsharpe.8020lab.com`** (`eed5ecc`, `visual-qa 0`), **10 active resumes** (`10/10 PASS`), 3 **`/learn`** skills, GitHub bio/`tandem` pin, X draft deletion, LinkedIn Article 2 scrub + About/Projects (`0` Present), Freelancer.com, and PeoplePerHour (`Portfolio (1)`).

## Open questions

- **Best-effort `latest_rl_hints.json` on immediate stdio exit (R1 `#9`, accepted):** reopen only if short-lived CLI calls need synchronous hints.
- **Unattended `launchd` TCC for `autopilot`:** keep manual doctor checks or grant macOS TCC to the launchd runner host.

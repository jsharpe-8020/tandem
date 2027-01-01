# Next steps: Tandem

Updated 2027-01-01 PT. `v3.6.1` (`9feb793`, `905/905`) is released, installed, and synced across site, 10 resumes, GitHub, X, LinkedIn, Freelancer.com, and PeoplePerHour.

## Do next

1. **Finish Upwork & Contra `Tandem Steplight` portfolio cards — Owner: Founder (~4 min).** Why: Upwork's `Next: Thumbnail` upload spinner hung (`blob:` preview), and Contra's `Add work` form rejected a 192-char Summary and synthetic `combobox "Skills"` input. First action: paste copy from `tandem-gigs/profile-copy-pack.md` and upload `johnsharpe-site-upgrade/assets/build-steplight.jpg` directly in browser (keep Contra summary under ~140 chars).
2. **Restart open MCP host sessions — Owner: Founder (~1 min).** Why: loads the installed `v3.6.1` binary (`9feb793`) into live host sessions.
3. **Review `com.8020lab.tandem-autopilot` TCC & `2027-01-02 19:00 PT` post drafter — Owner: Founder / Automated.** Why: `history.jsonl` showed `ax=false`, `screen_recording=false` on the `2026-12-31 18:30` launchd run and `dirty_worktree_skip` on `2027-01-01 09:30`. First action: decide whether to grant TCC for unattended launchd checks; review generated drafts when `run_post_draft.sh` opens HTML.

## Done (`2027-01-01`)

- Released **Tandem `v3.6.1`** (`9feb793`, `905/905` tests, `Tandem.dmg` on GitHub) with Y-axis drag sign fix and R1 hardening.
- Synced **`johnsharpe.8020lab.com`** (`eed5ecc`, deploy `c4194ff2-8302-4c9c-88b0-d790b04a83fc`, PDF `sha=645690a9db4f8eed`), **10 active resumes** (`10/10 PASS`), and `tandem-gigs/profile-copy-pack.md` (`c3e3096`).
- Applied all 3 **`/learn`** skill updates (`publish-x-linkedin`, `feature-map-scout`, `feature-map-8020lab`).
- Updated live profiles: scrubbed LinkedIn Article 2 (`...-fyy9c`), deleted X draft `2139077176767184896`, updated GitHub bio + `tandem` pin, updated LinkedIn About & added Project (`0` Present roles verified), published Freelancer.com item, saved PeoplePerHour `Portfolio (1)`.

## Open questions

- **Best-effort `latest_rl_hints.json` on immediate stdio exit (R1 `#9`, accepted):** reopen only if short-lived CLI calls need synchronous hints.
- **Unattended `launchd` TCC for `autopilot`:** keep manual doctor checks or grant macOS TCC to the launchd runner host.

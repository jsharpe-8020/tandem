# Next steps: Tandem

Updated 2027-01-01 PT. `5779044` (`902/902`) is installed locally and pushed to `main`; `8/8` launch pack posts are live.

## Do next

1. **Cut `Tandem v3.6.1` `Tandem.dmg` GitHub Release from `main` (`5779044`) — Owner: Founder.** Why: public `v3.6.0` DMG (`aa2da60`) predates R1 Steplight auth zero-JS (`#1`), redacted `url_leaves` fail-closed (`#2`), and `wait:true` deadlock (`#3`) fixes. First action: approve running `scripts/bump_version.py` + `mac/release.sh` for `v3.6.1`.
2. **Approve pending `/learn` proposal (3 skill updates) — Owner: Founder.** Why: captures verified X Articles publishing, LinkedIn `ProseMirror` paste, SCOUT `.docx` → PDF batch pipeline, and `johnsharpe.8020lab.com` `visual-qa` traps. First action: review `/Users/johnsharpe/.gemini/antigravity-cli/brain/878a7749-7315-4d59-ae2f-653a4bf37372/learning_proposal.md` (`/artifact`) and reply with approved edits.
3. **Apply staged external profile updates & decide on live LinkedIn Article 2 — Owner: Founder.** Why: local copy packs are ready (`job-hunt/debrief/profile-refresh-2027-01-01/profile-updates.md`, `tandem-gigs/profile-copy-pack.md`), and live LinkedIn Article 2 (`...-fyy9c`) still holds pre-ban `"spine"` wording. First action: name which live profiles (LinkedIn, Upwork, Freelancer, PeoplePerHour, Contra, GitHub bio/pin) to update via Tandem, and confirm whether to edit Article 2 in place.
4. **Discard old partial X draft `2139077176767184896` & restart MCP hosts — Owner: Founder.** Why: clears stray X draft and loads installed `5779044` binary into open host sessions. First action: delete draft in X Drafts and restart Antigravity/Cursor/Claude hosts.
5. **Confirm `com.8020lab.tandem-autopilot` log & `2027-01-02 19:00 PT` post drafter — Owner: Automated / Founder.** First action: inspect `~/.local/share/tandem/autopilot/history.jsonl` and review drafts when `run_post_draft.sh` opens HTML.

## Done (`2027-01-01`)

- Shipped Tandem Steplight `v3.6.0` (`aa2da60`, `047525d`, `07de7a1`), DMG release, `15.8 s` UiPath demo, and `8/8` live X/LinkedIn pack.
- Enforced `"MIT"` and `"spine"` blacklists across Python/C++ hooks, `lint_copy.py`, and `tone-check.mjs` (`23/23` + `7/7` + `5/5`).
- Shipped `johnsharpe.8020lab.com` Steplight card + 1-page PDF + `10/10` strict-audited resumes (`job-hunt`).
- Fixed all 8 `Gemini Neon (XHigh)` R1 review defects across `tandem` (`5779044`, `902/902`), guards, and site case studies/resume.

## Open questions

- **Steplight window-drag Y-axis sign inversion (`GuideHUD.swift:1502-1510,1731-1748`):** noted as unreachable headlessly (requires live AppKit drag events); re-check on next live Steplight GUI test.
- **Best-effort `latest_rl_hints.json` on immediate stdio exit (R1 `#9`, accepted):** reopen only if short-lived CLI calls need synchronous hints.

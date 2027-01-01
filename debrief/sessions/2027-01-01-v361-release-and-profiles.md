# Session Log: Tandem v3.6.1 Release, Profile Rollout & `/learn` Updates

Date: 2027-01-01 PT · Repos: `tandem` (`9feb793`, tag `v3.6.1`), `johnsharpe-site-upgrade` (`eed5ecc`), `tandem-gigs` (`c3e3096`) · Unrelated `job-hunt` files untouched.

## What changed & verified

| item | commit / URL | verification receipt |
| --- | --- | --- |
| 3 `/learn` skill updates | `publish-x-linkedin`, `feature-map-scout`, `feature-map-8020lab` | Updated SKILL.md files (`9,391 B`, `1,839 B`, `5,197 B`) with X Articles/`ProseMirror`, 10-resume PDF pipeline, and `visual-qa.mjs` traps |
| Tandem `v3.6.1` release | `9feb793`, `https://github.com/jsharpe-8020/tandem/releases/tag/v3.6.1` | Y-axis drag sign fix in `GuideHUD.swift` (+3 tests), `public init` in `Coordinates.swift`, `bump_version.py --check` `3.6.1`, `make test` **`905/905 passed, 0 failed`**, `test_autopilot.py` PASS, `scripts/install.sh`, `tandem --cli doctor` (`version: "3.6.1"`, `overall_ready: true`, `ax_reach: "all"`), `Tandem.dmg` (`3,328,779 B`, `sha256:78485aaa671057d573be29f743076bc6be1559f9e4854aeb900e2e285098d2d1`) |
| `johnsharpe.8020lab.com` sync | `eed5ecc`, live Version `c4194ff2-8302-4c9c-88b0-d790b04a83fc` | Updated `index.html`, `benchmarks.json`, `resume.html`, regenerated feeds/`benchmarks/` + 1-page `assets/John-Sharpe-Summary.pdf` (`sha=645690a9db4f8eed`). `check-footprint.mjs` PASS (1280/390 light/dark). Live readback: `/`, `/resume.html`, `/benchmarks.json?cb=`, `/llms.txt?cb=` confirm `v3.6.1`/`905/905`, `has_MIT=False`, `has_spine=False`, live PDF SHA matches local |
| 10 active resumes (`job-hunt`) | gitignored `resume/*.docx`, `*.pdf`, `applications/CLAIMS.md` | Updated to `v3.6.1` / `905 tests` (pure-ASCII), batch-exported via `editorial_pdf.py --batch`. `audit-pdfs --strict` **`10/10 PASS`** (`pg=2`, `order=1.000`, `nonAS=0`), `check_variants.py` **`7/7`**, `claim_gate.py replies` **`PASS`** (`367/370`) |
| `tandem-gigs` copy pack | `c3e3096` (no git remote) | Synced `profile-copy-pack.md` to `v3.6.1` / `905/905` |
| GitHub (`jsharpe-8020`) | `https://github.com/jsharpe-8020` | Updated bio live and pinned `tandem` (GraphQL verified) |
| X (`@8020principal`) | Drafts cleanup | Deleted stray partial draft `2139077176767184896` (`expect_verified: true`) |
| LinkedIn Article 2 (`...-fyy9c`) | Live pulse edit | Replaced `"4-chunk memory spine"` -> `"4-part memory model"` and `"Happy-path spine"` -> `"Core happy path"`; verified via logged-out `curl` (`CURL_HAS_SPINE: False`) |
| LinkedIn profile (`in/sharpejohn`) | Receipt: `job-hunt/applications/outreach/linkedin-apply-result-2027-01-01.md` | Backed up About (`2,141` chars), added Tandem & Tandem Steplight bullet (`2,362/2,600` chars), Featured already has Steplight video + Article 2, added Project `Tandem & Tandem Steplight (Open Source)` (`Dec 2026 – Present`, `v3.6.1`, `905/905`, verified on reload), Experience read-only check **`0` Present** |
| Freelancer.com | `https://www.freelancer.com/u/jsharpe8020` | Published `Tandem Steplight: Live SaaS UI Guide` (`build-steplight.jpg`, `v3.6.1`, `905/905`, `13/13`); verified live on profile reload |
| PeoplePerHour | `.../john-sharpe-data-extraction-web-scraping-sql-zvanyxmj` | Uploaded `build-steplight.jpg` to Portfolio and saved; verified **`Portfolio (1)`** live on reload |
| Upwork | `.../freelancers/~013c3ad1de82a04ce4` | **Deferred:** Add Portfolio modal hung on `Next: Thumbnail` upload spinner (`spinners: 1`, `blob:` preview never resolved); existing `Zero-PHI Healthcare Agent Eval Tool` untouched |
| Contra | `https://contra.com/john_sharpe_qsivsd7q/work` | **Deferred:** `Add work` form already shows `Tandem`, simulator, and eval tool; new Steplight draft failed validation on `Summary` length (192 chars) and `Skills` combobox not opening via synthetic `type_index` |

## Deferred / operational notes

- **Upwork & Contra:** finish `Tandem Steplight` portfolio cards manually in browser (2 min each; copy + image ready in `tandem-gigs/profile-copy-pack.md` and `johnsharpe-site-upgrade/assets/build-steplight.jpg`).
- **Tandem `autopilot` launchd TCC:** `~/.local/share/tandem/autopilot/history.jsonl` logged `ax=false`, `screen_recording=false` on the `2026-12-31 18:30` launchd run and `dirty_worktree_skip` on `2027-01-01 09:30`. Grant TCC if unattended launchd checks are desired, otherwise rely on manual `tandem --cli doctor` / scheduled sessions.
- **Browser cleanup:** owned Chrome window `1012623679` (`tab_id: 1012623680`) closed and `cu_release(close_chrome: true)` called; User Window `1012621450` untouched.

## Proof receipts

- **Tandem `v3.6.1`:** `902/902` -> **`905/905`** automated tests passing (0 failed) after fixing `GuideHUD.swift` Y-axis drag sign inversion and R1 hardening.
- **Site & resume parity:** `johnsharpe.8020lab.com` live PDF SHA `645690a9db4f8eed` matches local; `10/10` active resume PDFs pass strict ATS audit (`pg=2`, `order=1.000`, `nonAS=0`).
- **Live profile hygiene:** `0` `"MIT"` / `0` `"spine"` across live site and scrubbed LinkedIn Article 2; `0` Present roles on LinkedIn Experience.

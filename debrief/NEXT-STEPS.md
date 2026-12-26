# Next steps: agy-computer-use

Updated 2026-12-26. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Review and approve v3.2.0 OnlyTerp social drafts + pick rename direction — Owner: Founder.** Why: drafts, `1344×756` car hero image, and 16-name brainstorm are ready for approval before posting or pushing `d6cce19`/`b9e8e40`. First action: review `/Users/johnsharpe/work/launch-agy-cu/drafts/linkedin_onlyterp_v32.txt`, `x_onlyterp_v32.txt`, `agy_cu_racecar_v32_onlyterp.png`, and `naming_brainstorm.md` (top 3: `Axle`, `Pitlane`, `Tandem`).
2. **Restart pre-v3.2 live MCP host sessions + push `main` when ready — Owner: Founder.** Why: running IDE/terminal `agy-cu` processes retain the pre-v3.2 binary until restarted, and `d6cce19` / `b9e8e40` are committed locally only (`origin/main` is at `f6e73f8`). First action: open a fresh session, confirm `cu_status` reports `version: "3.2.0"` and `ax_reach: "all"`, and run `git push origin main` when ready.
3. **Run `make bench-quick` on idle desktop (v3.2.0) — Owner: Founder or Agent.** Why: confirms live Calculator/TextEdit checks and 13 held-out fault traps on `b9e8e40` without cursor/keyboard interference (`USER_TOOK_OVER`). First action: run `make -C /Users/johnsharpe/work/agy-computer-use bench-quick` while mouse and keyboard are idle.
4. **Optional: evaluate verb-prefix phrases (`Click to Delete`, `Save & Post`, `Proceed to Buy`) — Owner: Founder.** Why: Step-2 review noted `firstWordActionRegex` intentionally skips those mid-label phrases to avoid benign false positives (`"Like Priya's post"`). First action: decide whether to add `"click to"` / `"proceed to"` / `"save &"` prefixes to `Policy.firstWordActionRegex`.
5. **Optional: wire `ResourceLeaseTable.acquireTab` into `cu_chrome` and bench live CDP (`--remote-debugging-port=9222`) — Owner: Agent.** Why: enables concurrent multi-agent tab edits under `--daemon` and measures real CDP WebSocket speed vs `--osa-worker`.

## Resolved (2026-12-26)

- Shipped `agy-cu` v3.2.0 (`d6cce19`) with 5 OnlyTerp-inspired controls (`TerpPilot` + `gpuview`) and hardened all Step-2 adversarial review findings (`b9e8e40`, `579/579` unit tests, zero Swift warnings, `bench_v3.mjs` `1.59x` warm OSA speedup, `87%` minimal schema cut, zero orphaned `grip-helper` processes, zero `~/.cache/agy-cu/approvals.json` leakage).
- Generated and verified v3.2.0 car hero PNG (`1344×756`), passed all 3 copy graders + Zero-Context Reader on LinkedIn (`You:Me=14.00`, grade `6.4`) and X (`You:Me=3.00`, grade `3.8`), and drafted `naming_brainstorm.md`.

## Open questions

- Keep `agy-cu` or rename to `Axle` / `Pitlane` / `Tandem` (keeping `agy-cu` alias for one release)? (Owner: Founder.)

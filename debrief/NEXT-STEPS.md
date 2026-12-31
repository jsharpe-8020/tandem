# Next steps: Tandem

Updated 2026-12-31 PT. Commit `ba3fab9` (`855/855`, `ALL_AUTOPILOT_TESTS_PASS`, `HEADLESS_PASS`) is release-installed with both LaunchAgents loaded.

## Do next

1. **Restart open MCP host sessions to pick up installed `ba3fab9` — Owner: Founder.** Why: 9 `tandem` processes spawned before the `15:22`–`15:37` installs remain on prior in-memory binaries (`tandem --cli doctor`: `overall_ready: true`). First action: restart Antigravity/Claude/Cursor sessions hosting `tandem`.
2. **Confirm first unattended `18:30 PT` autopilot run — Owner: Founder.** Why: `com.8020lab.tandem-autopilot` is loaded with `runs = 0`; end-to-end `launchd` -> `agy -p` execution is unverified until it fires. First action: after `18:30 PT` on `2026-12-31`, inspect `~/.local/share/tandem/autopilot/history.jsonl` and `launchd.log`.
3. **Decide whether autopilot should also cut `Tandem.dmg` GitHub Releases — Owner: Founder.** Why: currently autopilot updates `origin/main` and installs locally via `scripts/install.sh`; GitHub Release stays at `v3.4.0`. First action: confirm whether `origin/main` + local install is sufficient or if `mac/release.sh` should be wired in.
4. **Monitor delayed recursive-learning post drafter (`2027-01-02 19:00 PT`) — Owner: Automated / Founder.** Why: `com.8020lab.tandem-recursive-post` waits for `date >= 2027-01-02` AND `>= 2` `shipped` autopilot rows, then opens `/Users/johnsharpe/Work/launch-tandem-recursive-post/index.html` (drafts only) and self-unloads. First action: review drafts when Chrome opens the page.
5. **Review Round-2 RL backlog in `dashboard.html` — Owner: Founder.** Why: `~/.local/share/tandem/dashboard.html` summarizes historical calls (`by_client`, `net_savings`). First action: open it and mark items in **RL Autopilot Backlog**.

## Done (2026-12-31 autopilot, telemetry fixes & R1 review)

- Shipped `fa7dffe` (async `hintsQueue`, deferred `#10`/`#11`, `dom_snapshot` `query`, twice-daily autopilot) and closed R1 review findings `#1`–`#8`, `#10`–`#15` in `ba3fab9` with `test_autopilot.py` and `run_post_draft.sh`.
- Verified `make test` (`855/855`), `test_autopilot.py`, `make bench-soak` (`orphan_count=0`), `bash scripts/install.sh`, `tandem --cli doctor`, and `plutil -lint` on both plists.

## Open questions

- **Best-effort `latest_rl_hints.json` on immediate stdio exit (R1 `#9`, accepted for now):** `cu_release` / `shutdownCleanup` pass `includeHints: false` to avoid blocking `648–1,538 ms` on full-history insights parsing; reopen only if short-lived CLI sessions need synchronous hints.
- **Unattended `agy -p` permission surface (`#2` residual):** GitHub text is sanitized/redacted and fenced, and the prompt forbids edits to `Policy.swift` and `scripts/autopilot/`; revisit if a sandboxed read-only GitHub pre-classifier becomes worthwhile.

## Accepted findings

- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

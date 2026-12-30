# Next steps: Tandem

Updated 2026-12-30 PT. Ordered by value. Each item: why, first action, owner.

## Do next

1. **Push local commits (`55cac37`, `f65084e`) & restart open MCP host sessions — Owner: Founder.** Why: running Antigravity, Claude, and Cursor hosts keep the pre-upgrade binary in memory until relaunched; `origin/main` is still at `6668dda`. First action: review `git log origin/main..HEAD`, push when ready, and restart active sessions.
2. **Decide whether to run live `tandem install` across harnesses — Owner: Founder.** Why: live `tandem install` (non-dry-run) was intentionally skipped so `~/.claude.json`, `~/.gemini/settings.json`, and VS Code `mcp.json` are not modified unasked. Claude Code now registers under `"tandem"` because `"computer-use"` is reserved. First action: run `.build/release/tandem install --dry-run` and confirm before running without `--dry-run`.
3. **Decide remaining external social edits & publish release if desired — Owner: Founder.** Why: LinkedIn Post `#02` Comment 1 (`7543829122565853184`) still says `"Starting-Line Race Demo"`, `7` X replies plus `4` top-level X posts still say `"MIT"`, and `mac/build/Tandem.dmg` has not been tagged/published as a GitHub release (so `scripts/download_install.sh` cannot fetch `latest/download/Tandem.dmg` yet). First action: choose keep/replace for social edits and whether to cut a release tag.
4. **Harden `editCodexTOML` and `editHermesYAML` edge cases — Owner: Agent.** Why: adversarial review reproduced comment/dotted-key/CRLF/unclosed-legacy edge cases in Codex TOML and `agy-cu`/quoted-key/bare-section/CRLF edge cases in Hermes YAML. First action: replay `debrief/repros/v35-installer-toml-yaml.swift` and fix both parsers with unit tests.
5. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) & Review Round-2 RL backlog — Owner: Agent / Founder.** Why: `chrome_cdp` is `false` on the default Chrome profile, and `dashboard.html` now tracks conservative `net_savings` and `by_client`. First action: launch isolated Chrome on port `9222` to benchmark CDP, or open `~/.local/share/tandem/dashboard.html`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Push `55cac37`+`f65084e` and publish `Tandem.dmg` as a GitHub release? | Founder | `scripts/download_install.sh` live URL |
| Run live `tandem install` (with or without `--with-daemon`)? | Founder | Multi-agent wiring beyond Antigravity |
| Replace/delete X replies & posts containing `"MIT"` and LinkedIn comment `"Starting-Line Race Demo"`? | Founder | External copy sweep closure |
| Add optional `--home` flag / `HOME` env override in `TandemInstaller` for safer CLI testing? | Founder | Automated CLI installer isolation |

## Deferred findings from review

- **Medium (`Installer.swift:683-726`, deferred):** `editCodexTOML` / `configureCodex` comment/dotted-key/CRLF/unclosed-legacy edge cases. Repro: `debrief/repros/v35-installer-toml-yaml.swift` (Section 3).
- **Medium (`Installer.swift:749-828`, deferred):** `editHermesYAML` legacy `agy-cu`/quoted-foreign-key/bare-`mcp_servers:`/CRLF edge cases. Repro: `debrief/repros/v35-installer-toml-yaml.swift` (Section 4).
- **Low (`TelemetryStore.swift` vs `tandem_hog.py`, accepted):** 0.1s binary-float tie difference (`2.6` vs `2.5` on `3.0 - 0.45`) in `net_seconds`.
- **Medium (`ChromeBridge.swift:542-575,3947`, accepted):** `eval` `args` alias indexing (`d[args.k]`) defense-in-depth limit.
- **Low (`ChromeBridge.swift:1563`, accepted):** Same-URL reload returns ready immediately when normalized `targetURL == preURL`.

# Session 2026-12-30: pond-insights-upgrade

Asked: Review `TedHaley` (especially `pond`) for Tandem insights, implement all recommended upgrades, then run `/session-debrief`.
Delivered: `55cac37` (`25` files) + Step-2 review fixes `f65084e` (`9` files), installed v3.4.0 binary, built `Tandem.app` & `Tandem.dmg` (gitignored).
Tests at close: `TANDEM_TELEMETRY=0 .build/release/tandem-tests` — `724/724 passed, 0 failed` (exit `0`).

## State re-checked at close

| item | evidence |
|---|---|
| Repo & binary | Local `main` at `f65084e` (ahead of `origin/main` `6668dda`, unpushed); installed via `scripts/install.sh` |
| Live `cu_status` & `doctor` | `host`: `Antigravity (pid 58542)`, `ax: true`, `ax_reach: "all"`, `screen_recording: true` |
| Dashboard & `net_savings` | `total_calls=4260`, `30d_calls=4260`, `24h_net_s=3978.6`, `24h_net_tok=-201899`; `visual-qa`: `0 finding(s)` |
| Swift/Python parity | `v35-telemetry-parity.py`: `kpis`, `by_client`, `net_savings.day` (`calls=2`, `tokens_saved=210`), `infh` rejection match |
| Energy & DMG | `bench_energy.py`: `cpu=0.0s`, `energy_impact_mean=0.0`, `peak_top_mem=17.0MB`; `mac/release.sh --dry-run` ok |
| `~` cleanup | Removed 4 files written when reviewer hit `NSHomeDirectory()` ignoring `HOME` (`~/.gemini/settings.json`, VS Code `mcp.json`, `~/.local/bin/{tandem,agy-cu}`) |

## Review findings (`6668dda..55cac37`, fresh clone)

| # | sev | where | defect | triage |
|---|---|---|---|---|
| 1 | high | `Installer.swift:200,565` | Claude Code reserves `"computer-use"`; `report.ok` ignored `"error"`; `isOurs` missed `~/.local/bin/tandem` | fix now (`f65084e`) |
| 2 | high | `DaemonServer.swift:406-460` | `tandem_control` spawned `CUSession` (event tap, journal, `--grip-helper`) and bumped `connected_clients` | fix now (`f65084e`) |
| 3 | high | `DaemonServer.swift:406`, `Session.swift:256` | Daemon `cli-*` ID bypassed `hostAttribution.clientName` in `telemetry.distinctId` | fix now (`f65084e`) |
| 4 | high | `Installer.swift:432-447` | Basename-only backups collided across Cursor/VS Code and Gemini/Windsurf | fix now (`f65084e`) |
| 5 | med | `Installer.swift:508-524` | DMG layout skipped `Contents/Resources/plugin/*` | fix now (`f65084e`) |
| 6 | med | `TelemetryStore.swift:558`, `tandem_hog.py:528` | `net_savings` credited `ok:false` `in_script` rows and skipped overlap dedup (`30d: 4785 > 4258`) | fix now (`f65084e`) |
| 7 | med | `TelemetryStore.swift:409`, `tandem_hog.py:50,70` | `pct` rounding drift and `parse_since_seconds("infh")` accepted in Python | fix now (`f65084e`) |
| 8 | med | `Installer.swift:683-726` | `editCodexTOML`: comment match, dotted foreign key, CRLF duplicate, unclosed legacy | next step (`v35-installer-toml-yaml.swift`) |
| 9 | med | `Installer.swift:749-828` | `editHermesYAML`: `agy-cu` not migrated, quoted foreign key, bare `mcp_servers:\n`, CRLF | next step (`v35-installer-toml-yaml.swift`) |
| 10 | med | `.claude-plugin/plugin.json:15` | Hardcoded `${HOME}/.local/bin/tandem` vs PATH install order | fix now (`f65084e`) |
| 11 | low | `Installer.swift:661` | Updating own JSON entry dropped custom `args`/`env` | fix now (`f65084e`) |
| 12 | low | `Installer.swift:420` | `removePathLinks` deleted foreign relative `agy-cu -> tandem` | fix now (`f65084e`) |
| 13 | low | `ProcessAttribution.swift:139,287` | Substring false match (`/gemini-notes/`, `Organized.app`) and `+build` semver | fix now (`f65084e`) |
| 14 | low | `Sources/tandem/main.swift:329` | Hardcoded author path `/Users/johnsharpe/Work/tandem/scripts/tandem_hog.py` | fix now (`f65084e`) |

Live Chrome held an open `NSOpenPanel` sheet (`cg_window_id: 3795`), so live-host `close_tab`/`close_window` checks returned `MODAL_SHEET_OPEN` (expected guard).

## Fixes applied (`f65084e`)

- #1: Claude Code CLI uses `"tandem"`, `isOurs` widened, agent `"error"` sets `report.ok=false`.
- #2–#5, #11–#13: Session-free `tandem_control` peek, `cli-*` `distinct_id`, FNV-1a hashed backups, DMG `Contents/Resources/plugin` fallback, JSON `args`/`env` preservation, resolved symlink unlink check, segment-exact harness matching, `+build` semver strip (`8` new checks, `724/724`).
- #6, #7, #10, #14: Shared overlap dedup + `ok`-gated credit, half-away-from-zero `pct` + `math.isfinite`, `"command": "tandem"` manifest, removed hardcoded path. Proof: `v35-telemetry-parity.py` + `4260 == 4260`.

## Learning folded back & action log

- `CLAUDE.md` (`4` lines) and `LEARNINGS.md` updated; repros saved in `debrief/repros/v35-*.{swift,py}`; `retro-archive.md` appended.
- Built `55cac37` (`716/716`), fixed live `claude mcp get` stdin hang, ran `visual-qa` (`0` findings), reviewed in isolated clone, reverted `~` writes, fixed #1–#7 & #10–#14 (`f65084e`, `724/724`), deleted clone after symlink check, backed up, ran final verifier.

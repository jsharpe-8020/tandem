# Session 2026-12-30: installer-hardening-and-social-sweep

Follow-on log to [2026-12-30-pond-insights-upgrade.md](2026-12-30-pond-insights-upgrade.md) (never edited). Covers `9f35c10`, peer commit `1f5733f`, Step-2 adversarial review fixes `31d3621`, and the external social copy sweep.

## Scope

- Reconciled peer commit `1f5733f` (`benchmarks/ledger.json`, `README.md`, `llms.txt`).
- Fixed installer hardening gaps from isolated adversarial review of `9f35c10` (`31d3621`, `751/751` tests).
- Completed founder-approved external edits: LinkedIn Post `#02` Comment 1 in place + 7 X replies deleted and reposted clean (`4` top-level X media threads kept).
- Terminated stray temp headless Chrome `PID 22577` (`/private/tmp/tandem-headless-22570-9223`) that had hijacked `osa_worker` AppleScript routing away from signed-in GUI Chrome `PID 1271`.
- Opened all `8` updated posts in one kept-open Chrome window (`chrome_window_id: 1012622221`).

## Adversarial review triage (`9f35c10`, isolated clone)

| # | severity | file:line | defect | triage |
| --- | --- | --- | --- | --- |
| 1 | high | `main.swift`, `Installer.swift:81` | Missing `--home`, `--home=<path>`, or `TANDEM_HOME=""` silently fell back to real `NSHomeDirectory()` | fix-now (`31d3621`) |
| 2 | high | `Installer.swift:804-853` | Unclosed legacy marker stripped foreign `computer-use`, `-helper`, and unrelated keys | fix-now (`31d3621`) |
| 3 | high | `Installer.swift:765-792` | `hasForeignCodexServer` missed 6 valid TOML forms (`[mcp_servers]`, spaces, dots, quoted parent, inline table) | fix-now (`31d3621`) |
| 4 | high | `Installer.swift:932-939` | Hermes `sliceIsOurs` matched comments and nested `env.command` | fix-now (`31d3621`) |
| 5 | medium | `main.swift`, `Installer.swift:81` | `--home ""`, `--home --no-launchd`, `--home ./relhome` wrote to CWD or broken relative symlinks | fix-now (`31d3621`) |
| 6 | medium | `Installer.swift:1054-1088` | `configureLaunchAgent` ran `launchctl` without `isRealHome()` | fix-now (`31d3621`) |
| 7 | medium | `Installer.swift:881-972` | Hermes missed quoted `"mcp_servers":`, sequence `- foo`, and deleted untouched bare `mcp_servers:` | fix-now (`31d3621`) |
| 8 | medium | `Installer.swift:731-762` | Stateless TOML comment stripper false-positived on multiline `"""`/`'''` strings | fix-now (`31d3621`) |
| 9 | low | `Installer.swift:913-919` | Hermes missed `"computer-use" :` with space before colon | fix-now (`31d3621`) |
| 10 | low | `debrief/repros/v35-telemetry-parity.py:13` | Missing binary raised uncaught `FileNotFoundError` | fix-now (`31d3621`) |

**Side-effect disclosure:** reviewer probe of `#1` with `HOME=<scratch>` fell through to `/Users/johnsharpe` and overwrote `~/.gemini/config/plugins/computer-use/bin/tandem` (debug build) and `mcp_config.json` at `15:59`; restored with release `bash scripts/install.sh`.

## State at close

| item | evidence |
| --- | --- |
| Tandem `main` (`origin/main`) | `31d3621` (code fixes); `751/751 passed, 0 failed` (`TANDEM_TELEMETRY=0`) |
| Parity probe | `python3 debrief/repros/v35-telemetry-parity.py` -> exact match (`net_seconds=2.5`, `parse_since_seconds("infh")`: `swift_rc=2`, `py_val=None`) |
| Release install | Restored via `bash scripts/install.sh` + `tandem --cli doctor` |
| Chrome processes | Only GUI Chrome `PID 1271` running (`PID 22577` terminated) |
| LinkedIn Post `#02` Comment 1 | `7543829122565853184`: `"See the full benchmarks:"`, `pCount=16/16`, signed-out `curl` clean |
| X replies replaced (`7/7`) | Old `404`, new `200` (`2138422649701417158`, `2138422686967841139`, `2138422723345072162`, `2138422759516762243`, `2138422833193885959`, `2138422868036006278`, `2138422904639594538`) |
| X top-level kept (`4/4`) | `2138006881016889380`, `2135111796101157170`, `2134166675033637291`, `2133718579862528297` (`HTTP 200`) |
| Social repro script | `~/work/debrief/repros/verify-social-mit-sweep-2026-12-30.py`: green `ALL_PASS` (`0`), red `--check-id 2138006958292828443` caught `MIT hits=1` (`1`) |
| Open 8th X reply | `2138006958292828443` (Dec 29, `0` likes, `13` views, `"MIT repo:"` below `"Show more"`) left untouched pending decision |
| Backup zip | `/Users/johnsharpe/Backups/tandem/tandem-20261230-1604-176e4a7.zip` (`2243 KB`, `113 files`, `HEAD 176e4a7`, `--no-drive`) |

## Action log

- Terminated leaked temp headless Chrome `PID 22577` and edited/reposted LinkedIn Comment 1 + 7 X replies in isolated background tab `1012622208`.
- Ran `verify-social-mit-sweep-2026-12-30.py` green + red runs and live X search (`from:8020principal MIT filter:replies`), catching `2138006958292828443`.
- Reviewed `9f35c10` in isolated clone `/private/tmp/tandem-review-9f35c10`, reproduced `#1`–`#10`, fixed all 10 in `31d3621` with 24 new assertions, removed review clone after symlink check, and restored release install.

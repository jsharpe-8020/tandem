# Session log: 2026-12-31 — Orphan Headless Chrome Fix & Review

Trigger: founder asked to investigate orphaned `PID 27654` (`tandem-headless-13012-9223`) from `2026-12-31` `06:22` PT, fix the leak, push/install Tandem, and run `/session-debrief`.

## Root cause

Telemetry (`~/.local/share/tandem/telemetry/events.jsonl`, session `f589d731`, `pid 13012`, `2026-12-31T14:22Z`) showed `cu_chrome.headless_scrape` at `seq 1-3` spawned `--headless=new` Chrome `PID 27654`, `cu_release` ran at `seq 6`, then `headless_scrape` ran again at `seq 7` before clean EOF exit. Three defects caused repeat `NEEDS_PERMISSION` errors on GUI Chrome scans:

1. `CUSession.shutdownCleanup` never called `chromeBridge.stopHeadlessChrome()`, and `exit(0)` / `_exit(0)` skips `ManagedHeadlessChrome.deinit`.
2. `ChromeBridge.headlessScrape` left the headless worker alive after closing its scratch tab, letting `tell application "Google Chrome"` in `osa_worker` route Apple Events to headless Chrome.
3. GUI Chrome lookups selected `.first` from `com.google.Chrome` without filtering `--headless` processes, and `SessionJournal.reapOrphanedSessions` skipped `/private/tmp/tandem-headless-<pid>-<port>` dirs.

## Verified fixes shipped (`3f91b86`, pushed `98b611f..3f91b86` to `origin/main`)

- `ProcessAttribution.swift`: added `processArguments(of:)` via `sysctl([CTL_KERN, KERN_PROCARGS2, pid])`.
- `ChromeCDPClient.swift`: added `ManagedHeadlessChrome` profile/lock parsers, headless argv matchers, `terminateProcessSafely`, and `reapOrphans`.
- `ChromeBridge.swift`: added `isHeadlessChromeProcess`, `runningGUIChromeApps`, `reapOrphanHeadlessChromeIfMultipleRunning`, `defer { stopHeadlessChrome() }` in `headlessScrape`, orphan reap before spawn in `ensureHeadlessChrome`, and GUI-only filtering in `resolveDirectChromePid` / `ensureChromeLaunched`.
- `Session.swift`: unconditional `stopHeadlessChrome()` in `shutdownCleanup` and `cu_release`; GUI-only filter in `resolveChromeProcess`; orphan reap guard in `handleChrome`.
- `SessionJournal.swift` & `tandem/main.swift`: integrated headless reaping into `reapOrphanedSessions` (even when `journalDir` is missing) and updated `--cli doctor` `chrome_running` check.
- `Sources/tandem-tests/main.swift`: added `runHeadlessOrphanFixTests()` (10 checks).
- Sibling root: `/Users/johnsharpe/work/cream-range-watch` `d34477a` closed Open Question #2 in `debrief/NEXT-STEPS.md` (`lint_md.py`: `0 error(s)`).

## Adversarial review (`3f91b86`, isolated clone)

Repro harness copied to `debrief/repros/2026-12-31-headless-r1/run_probes.sh`. All 6 findings were independently replayed. **Deferral reason:** a live peer `agy` session held uncommitted edits across `Makefile`, `AuditLog.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `MCPProtocol.swift`, `OutputGuard.swift`, `Session.swift`, `tandem-tests/main.swift`, and `benchmarks/mcp_soak_recovery.py`, so no Swift files were touched during debrief.

| # | severity | file:line | defect | trigger (reach) | observed / expected | triage |
|---|---|---|---|---|---|---|
| 1 | medium | `ChromeCDPClient.swift:875-878` | Same-PID `profileDir` collision (`getpid()` + `port` only) | Two daemon clients calling `headless_scrape` on `9223` (normal use) | `samePath=true`, `existsAfterBStop=false` / unique per-instance suffix | next-step (deferred: peer-dirty) |
| 2 | medium | `ChromeBridge.swift:100-143,5649-5654` | Concurrent `cu_chrome` kills active `headless_scrape` worker and calls `stop()` under `headlessLock` | Parallel MCP `cu_chrome` calls on one session (normal use) | Pinned-only; no in-flight refcount / refcount + `stop()` outside lock | next-step (deferred: peer-dirty) |
| 3 | medium | `ChromeCDPClient.swift:1016-1037` | `reapOrphans` deletes `profileDir` when `processArgs` returns `nil` for a live `SingletonLock` PID | `sysctl` `ENOMEM`/`EPERM`/`argc>=4096` (normal use) | `orphans=1 killed=0 removed=1` / set `stillRunning=true` | next-step (deferred: peer-dirty) |
| 4 | medium | `ProcessAttribution.swift:273-310` | Empty `argv[0]` shifts array left and leaks `envp[0]`; no `ENOMEM` retry; `argc>=4096` returns `nil` | Process with `argv[0]==""` or `>=4096` args (normal/misuse) | `args=["--flag",...,"TERM_PROGRAM=rex"]`, `count=-1` / preserve `""`, retry `ENOMEM` | next-step |
| 5 | low | `ChromeCDPClient.swift:930-947` | `matchesHeadlessProfileArgs` rejects trailing `/`, `//`, `/var` alias | Non-canonical `--user-data-dir=` (normal use) | `removed=1 killed=0`, `matches=false` / canonicalize both paths | next-step |
| 6 | low | `Session.swift:1257,3109` | Unfiltered `com.google.Chrome` lookup in `openApp`/`closeAppSafely` | `cu_apps` open/close during active headless worker (normal use) | Pinned-only / route through `runningGUIChromeApps()` | next-step |

- **Not reproduced:** `terminateProcess == false` deleting dir (`removed=0`); symlink deletion (`symlinkExists=true`); regular file entry deletion (`orphans=0`); custom `journalDir` with `headlessTmpDir == nil` touching `/private/tmp` (`headlessFound=0`); `cu_release(close_chrome: false)` skipping `stopHeadlessChrome` (`dirExistsAfter=false`).
- **Considered, not reachable:** `--headless=false` / `--headless=0` / `-- --headless` false positives in `isHeadlessChromeArgs`; `parseSingletonLockTarget("-42")`; trailing slash on `SessionJournal.defaultDir`.
- **Claims held:** `parseProfileDirName`, `parseSingletonLockTarget`, `processArguments` (normal/spaces/UTF-8/dead PIDs), `reapOrphans` symlink & `terminate==false` guards, `SessionJournal` isolation, `cu_release(close_chrome: false)` cleanup, `ensureHeadlessChrome(port: 0)` guard.

## Verification evidence

- `TANDEM_TELEMETRY=0 .build/release/tandem-tests` (`baseline-tests.log`, exit `0`): `813/813 passed, 0 failed`.
- `bash scripts/install.sh` (exit `0`): installed `/Users/johnsharpe/.gemini/config/plugins/computer-use/bin/tandem` (ad-hoc signed `3752576` B; symlinked from `~/.local/bin/tandem`). Zero warnings in edited files (one pre-existing `Thread.sleep` warning in `tandem-tests/main.swift:4300`).
- `tandem --cli doctor` (exit `0`): `overall_ready: true`, `chrome_running: true`.
- `tandem --cli reap` (exit `0`): `ok: true`, `headless_orphans_found: 0`, `headless_dirs_removed: 0`.
- `ls -ld /private/tmp/tandem-headless-*` and `pgrep -fl "headless=new"`: none present.

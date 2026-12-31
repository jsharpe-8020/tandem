# Session log: 2026-12-31 — Orphan Headless Chrome Round-2 Fixes (`#1`–`#6`)

Continues [2026-12-31-orphan-headless-chrome-fix.md](2026-12-31-orphan-headless-chrome-fix.md).
Trigger: founder asked to fix all remaining items after peer commit `3ac9582` landed cleanly.

## Verified fixes (`e622e22`)

- **#1 (`ChromeCDPClient.swift`):** `ManagedHeadlessChrome.init` appends an 8-char lowercase hex UUID suffix to `profileDir` (`tandem-headless-<pid>-<port>-<hex>`); `parseProfileDirName` accepts both legacy 2-part and 8-hex 3-part names while rejecting invalid suffixes.
- **#2 (`ChromeBridge.swift`):** added `headlessInFlight` refcounting, `extraHeadlessWorkers` isolation for concurrent different-port calls, `hasActiveHeadlessChrome`, and moved every `stop()` call outside `headlessLock`; `reapOrphanHeadlessChromeIfMultipleRunning()` skips stopping an active bridge worker; `headlessScrape` acquires/releases via `acquireHeadlessScrapeWorker` / `releaseHeadlessScrapeWorker`.
- **#3 (`ChromeCDPClient.swift`):** `reapOrphans` sets `stillRunning = true` and preserves `profileDir` when `SingletonLock` points to a live PID whose `processArgs` returns `nil`.
- **#4 (`ProcessAttribution.swift`):** extracted `parseProcArgs2(_:)` using XNU pointer-size alignment after `exec_path` (fixing empty `argv[0] == ""` shifting into `envp[0]`), raised `argc` bound to `65_536`, and added 3-attempt `ENOMEM` retry in `processArguments(of:)`.
- **#5 (`ChromeCDPClient.swift`):** added `canonicalizeTempPath` (standardizes, strips trailing `/`, normalizes `/private/tmp` -> `/tmp` and `/private/var` -> `/var`) for `matchesHeadlessProfileArgs`.
- **#6 (`Session.swift`):** routed `com.google.chrome` lookups in `openApp` and `closeAppSafely` through `ChromeBridge.runningGUIChromeApps()`.
- **`Sources/tandem-tests/main.swift`:** expanded `runHeadlessOrphanFixTests()` (now `async`) covering `#1`–`#6`, `cu_release(close_chrome: false)`, `terminateProcess == false`, symlink `lstat` preservation, custom `journalDir` isolation, and all 8 mod-8 `exec_path` alignments.

## Repro replay (`debrief/repros/2026-12-31-headless-r1/run_probes.sh`)

- `1a_processArgs_nil`: `removed=1 dirExistsAfter=false` -> `removed=0 dirExistsAfter=true`.
- `1b_trailing_slash`: `killed=0 removed=1` -> `killed=1 removed=2` (`killedPids=[77772]`).
- `1c_private_var_alias`: `matches=false` -> `matches=true`.
- `2a_same_pid_profile_collision`: `samePath=true` -> `samePath=false` (`tandem-headless-15297-9223-1980df0e`).
- `4e_empty_argv0`: `envp[0]` leaked -> `["", "--flag", "hello world", "", "café", "sleep"]` (`count=6`).
- `4f_many_args_4100`: `nil` -> `count=4100`.
- `5d_matches`: `trailing_slash_in_arg`, `trailing_slash_in_dir`, `double_slash_in_arg`, `var_alias` all `true`; `user_data_dir_only_no_headless` remains `false`.

Note: `2b_workerB_stop_wipes_workerA_dir` in the saved probe script explicitly passes the same `profileDir` to both workers; the new unit test `Headless #1` verifies default same-PID instances use distinct dirs and stopping B preserves A.

## Verification & install

- `make test` (exit `0`, logged to scratch `r2-tests.log`): **`840/840 passed, 0 failed`**, zero warnings in touched files.
- `bash scripts/install.sh` (exit `0`): rebuilt and ad-hoc signed `/Users/johnsharpe/.gemini/config/plugins/computer-use/bin/tandem`. (One pre-existing `Thread.sleep` warning in `tandem-tests/main.swift:4300`.)
- `tandem --cli doctor` (exit `0`): `overall_ready: true`, `chrome_running: true`.
- `tandem --cli reap` (exit `0`): `ok: true`, `headless_orphans_found: 0`, `headless_dirs_removed: 0`.

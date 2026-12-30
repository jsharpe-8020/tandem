# Hand-off: Tandem (formerly agy-computer-use)

Updated 2026-12-30 PT. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety | `Sources/TandemCore/`, `Sources/CTandemFast/` | Tandem v3.4.0: `direct_ae` Mach-port Apple Events, `cdp_cpp` loopback WebSocket CDP, `ManagedHeadlessChrome`, `send_to_back` (Chrome + native), `AXEngine.liveFrontmostApp()` focus restore, deferred JS `navigate`, safe JSON `args` on `cu_chrome(eval)`, `compactToolTrace` |
| Entrypoint & CLI | `Sources/tandem/main.swift` | `--profile full\|minimal`, `--daemon`, `--connect`, `--osa-worker`, `--grip-helper`, `--cli status\|doctor\|apps\|reap\|replay\|export-fault\|export-trajectory\|insights\|dashboard\|recipes\|approvals\|approve <id>` |
| PostHog analytics | `scripts/tandem_hog.py` | Pure stdlib script generating redacted `backfill_transcripts.jsonl`, `rl_digest.json`, `rl_playbook.md`, and Warm Paper `dashboard.html` |
| Native test suite | `Sources/tandem-tests/main.swift` | 702 deterministic checks covering v2.x–v3.4.5, `CTandemFast`, background/focus restore, `send_to_back`, `isNavigationReady`, `eval` `args`, `compactToolTrace`, and `direct_ae_pct` |
| Benchmarks | `benchmarks/bench_v3.mjs`, `benchmarks/run_benchmarks.mjs` | Schema, IPC, concurrent reads, journal fold, OSA microbench, and fault traps |
| Antigravity plugin | `plugin/`, `scripts/install.sh` | Installs `tandem` v3.4.0, `agy-cu` symlink, and `tandem_hog.py` into `~/.gemini/config/plugins/computer-use/` |
| External session logs | `/Users/johnsharpe/work/debrief/sessions/2026-12-30-tandem-and-social-pulitzer-sweep.md` | Cross-repo pointer for 2026-12-30 LinkedIn, X, Pulse, and portfolio edits; saved where peers expect: yes |

## Key SHAs (`main`, `jsharpe-8020/tandem`)

- `b25e4bd`: pre-session `origin/main` baseline (`upload_file` polling + `eval`-streak hint).
- `4e90d5e`: keep background `navigate`, `new_window`, and `new_tab` from raising over active window.
- `faaddeb`: default `cu_apps(open)` to background; launch/keep Chrome behind frontmost app.
- `13aa9cc`: defer `jsNavigateExpression` via `setTimeout(..., 0)`, block `-1712` fallback, add `eval` JSON `args`, compact `cu_script` traces, surface `direct_ae_pct` and `slow_osa_fallback_calls`.
- `a7ef3a7`: add `send_to_back` for Chrome and native windows; replace stale `NSWorkspace.shared.frontmostApplication` checks with `AXEngine.liveFrontmostApp()`.
- `299dc27`: Step-2 review fixes (`isNavigationReady`, `shouldSkipChromeSendToBack`, `cu_scope` window routing, `navigate()` `-1712` guard, `new_tab`/`new_window` auto-launch policy, `direct_ae_pct` denominator, `serializeEvalArgs` escaped byte limit).

## Run and verify

```bash
make test                                  # Release build + 702 unit tests
TANDEM_TELEMETRY=0 .build/release/tandem-tests
bash scripts/install.sh                    # Install tandem + agy-cu + plugin files
tandem --cli doctor                        # Verify AX, Screen Recording, Chrome/CDP
tandem --cli insights --since 1d           # 24h KPIs, direct_ae share, slow fallbacks
tandem --cli dashboard --sync --open       # Rebuild and open Warm Paper dashboard.html
```

## Verification status (2026-12-30 PT, HEAD `299dc27`)

- `make test` & `TANDEM_TELEMETRY=0 .build/release/tandem-tests`: **`702/702 passed, 0 failed`**, exit `0`.
- `bash scripts/install.sh`: installed `/Users/johnsharpe/.gemini/config/plugins/computer-use/bin/tandem` (v3.4.0, `ax: true`, `ax_reach: "all"`, `screen_recording: true`, `policy_mode: "builtin_defaults"`).
- Live stdio smoke test: `new_window(url: "https://example.com", background: true, wait_ready: true)` -> `navigate(url: "https://example.org", wait_ready: true)` returned `url: "https://example.org/"`, `title: "Example Domain"`, `stb_reason: "already_background"`, `close_ok: true`, `release_ok: true`, frontmost app unchanged (`com.google.Chrome`).
- Prior `a7ef3a7` live checks: `7/7` (Chrome frontmost) and `3/3` (`Rex` frontmost: `send_to_back` tucked Chrome behind `win1` without stealing focus from `com.superlogical.rex`).
- `tandem --cli insights --since 1d`: `calls=1034 (nested_in_script=2090)`, `sessions=36`, `ok=96.62%`, `p50=258.46ms`, `direct_ae=77.34%`, `slow_fallbacks=28` (pre-`299dc27` denominator; new events include `osascript`).
- Backup zip: `/Users/johnsharpe/Backups/tandem/tandem-20261230-1320-cab9350.zip` (`2108 KB`, `92 files`, `HEAD cab9350`, `--no-drive`).

## Known limits

- macOS 14+ only; `chrome_cdp` (`127.0.0.1:9222`) is unreachable in default Chrome, so CDP `dom_snapshot`/`waitForNetworkIdle` and async WebMCP stay unit-tested only.
- `validateJavaScript` is defense-in-depth, not a sandbox: `cu_chrome(eval)` `args` enables alias indexing (`const d = document; return d[args.k];`), and `w["fetch"]` was already reachable before `args`.
- Running MCP host sessions keep the previous binary until restarted.
- Same-URL reload in `isNavigationReady` returns immediately when normalized `targetURL == preURL` (does not stamp a per-navigation JS token).

## Decisions in force

- Keep `cu_*` tool names, `computer-use` slot, and `16` full / `4` minimal MCP surface.
- Keep `serverInstructions` `< 2,048 B` retaining `"Browser vs native routing"` and `"JSON.stringify"`.
- Store hostname-only `domain` in telemetry; never persist raw URLs, query strings, JS code, typed text, or selectors.

# Session 2026-12-30: radar-hardening

Asked: build approved recursive radar items `#1`, `#2`, `#3`, `#5a`, and `#7b` in Tandem.
Delivered: hard read-only Chrome/native mode (`READ_ONLY_BLOCKED`), financial-verb destructive gates + headless card fallback + `cu_run` `leftovers`, `SafeFileSink` CWE-22 hardening across 6 sinks, explicit `RESPONSE_TOO_LARGE` payload caps, and `source: self_check` telemetry filtering.
Test suite at close: `make -C /Users/johnsharpe/work/tandem test` -> `791/791 passed, 0 failed` (exit `0`).

## Review findings

| # | severity | where | defect | trigger (reach) | repro | triage |
|---|---|---|---|---|---|---|
| 1 | high | `Sources/TandemCore/OutputGuard.swift:145` | `URL(fileURLWithPath:).standardizedFileURL.path` ran *after* `/tmp`->`/private/tmp` and `/var`->`/private/var` normalization, reverting paths to symlinks on macOS | Calling `SafeFileSink` on `/tmp` or `/var/folders` (normal use) | `make test` -> `770/780 passed, 10 failed` | fix now |

Not reproduced: `read_only: true` rejecting `click_index` before Chrome dispatch, financial-verb detection (`Refund`, `Payout`, `Wire`, `Disburse`, `Debit`, `Reimburse`), `buildLeftoversSummary`, `enforceByteLimit` at cap+1, and `computeInsights` `self_check` exclusion all passed first run.

## Fixes applied

- #1: introduced `SafeFileSink.canonicalizePath` running `.standardizedFileURL.path` *before* `normalizeSystemRootAlias` (`OutputGuard.swift`). Proof: `make test` -> `791/791 passed, 0 failed` (exit `0`).

## Learning folded back

- `CLAUDE.md` pointer: present. Project skill: none. Retro entry: logged with relay root `reply-leaderboard-2026-12-30`.

## Action log

- Added `.readOnlyBlocked` / `.responseTooLarge` (`Errors.swift`, `ControlPlane.swift`), `read_only` mode (`Session.swift`, `MCPProtocol.swift`), financial verbs + parent-card context (`Policy.swift`, `ChromeBridge.swift`), `leftovers` (`ActionRunner.swift`), `SafeFileSink` (`OutputGuard.swift`, `CaptureEngine.swift`, `PlanCache.swift`, `StuckDetector.swift`, `SessionJournal.swift`, `TelemetryStore.swift`), `enforceByteLimit` (`ChromeBridge.swift`), and `self_check` tagging/exclusion (`TelemetryStore.swift`, `Session.swift`).
- `make install` deferred so live MCP sessions stay uninterrupted.

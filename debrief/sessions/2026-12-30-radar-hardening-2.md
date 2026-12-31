# Session log: 2026-12-30 — Radar Hardening Round-2 Review & Ship

Continues [2026-12-30-radar-hardening.md](2026-12-30-radar-hardening.md).
Trigger: round-2 `/session-debrief` adversarial review, fixes, release install, and push.

## Verified round-2 fixes (`796b3d1`, pushed to `origin/main`)

- `Session.swift`: moved `isReadOnlyActive` before `idempotencyLedger.reserve` and
  `journal.recordStepIntent`; blocked mutating `cu_apps` and `cu_system` actions;
  prevented `cu_scope(read_only:false)` from clearing `sessionReadOnly`;
  validated `max_bytes >= 1`.
- `Policy.swift`: added financial verbs (`refund`, `payout`, `debit`, `disburse`,
  `reimburse`, `withdraw`, `settle`, `remit`, `bank transfer`, `save & charge`,
  `manual charge`, `charge now`) to `anywhereStrongActionRegex`; added `withdraw`,
  `settle`, `remit`, and word-boundary `\b(?:pay|charge)\b` to dialog cues.
- `ChromeBridge.swift`: failed closed on `max_bytes <= 0` in `enforceByteLimit` and `networkBody`; fixed `hardCeiling = min(maxBytes, defaultMaxResponseBytes)`; truncated `networkBody` on UTF-8 byte boundaries instead of `Character` count.
- `OutputGuard.swift`: switched post-rename `Darwin.chmod(validated, mode)` to pre-close `Darwin.fchmod(fd, mode)`.
- `ActionRunner.swift`: propagated `intermediateStateChanged || !stepResults.isEmpty` on `failureResponse` so `RunResult` matches `leftovers["mutated_before_failure"]`.
- `Sources/tandem-tests/main.swift`: added regression assertions for non-first-word financial labels, dialog cues, and non-positive `max_bytes`.

## Verification & release

- `make test`: **`803/803 passed, 0 failed`**, exit `0`.
- `bash scripts/install.sh && tandem --cli doctor`: installed release binary (`overall_ready: true`, `ax: true`, `screen_recording: true`, `input_monitoring: true`).
- `git fetch origin && git push origin main`: `5a3378e..796b3d1 main -> main`.

## Deferred findings

- Full `openat`/`renameat` fd-pinning in `SafeFileSink.writeFileSafe` (`OutputGuard.swift`).
- Routing `TelemetryStore.computeNetSavings`/`computeInsights` reads through `SafeFileSink.validateReadPath` and restricting caller-supplied `telemetry_source`.

## Founder observation logged

- Tandem speeds up daily work and clears busy work fast (added to `LEARNINGS.md`).

# Next steps: agy-computer-use

Updated 2026-12-26. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Review local commits (`d6cce19..HEAD`) and push `main` when ready — Owner: Founder.** Why: v3.2.0 and v3.3.0 (`8c592b6`, `28c9839`) are installed locally and passing `621/621`, while `origin/main` remains at `f6e73f8`. First action: inspect `git log --oneline f6e73f8..HEAD`, restart open MCP host sessions to load `v3.3.0`, and run `git push origin main`.
2. **Review v3.2.0 OnlyTerp social drafts + pick rename direction — Owner: Founder.** Why: drafts, `1344×756` car hero PNG, and 16-name brainstorm remain staged without external posting. First action: review `/Users/johnsharpe/work/launch-agy-cu/drafts/linkedin_onlyterp_v32.txt`, `x_onlyterp_v32.txt`, `agy_cu_racecar_v32_onlyterp.png`, and `naming_brainstorm.md` (top 3: `Axle`, `Pitlane`, `Tandem`).
3. **Run `make bench-quick` on idle desktop (v3.3.0) — Owner: Founder or Agent.** Why: verifies live Calculator/TextEdit paths and 13 held-out fault traps on `28c9839` without cursor/keyboard interference (`USER_TOOK_OVER`). First action: run `make -C /Users/johnsharpe/work/agy-computer-use bench-quick` while mouse and keyboard are idle.
4. **Live-verify CDP WebSocket mode (`--remote-debugging-port=9222`) & async WebMCP — Owner: Agent.** Why: `chrome_cdp_reachable` is currently `false`, so `CDPNetworkTracker` and async WebMCP promise support are unit-tested only. First action: launch an isolated Chrome profile on port `9222`, measure CDP `dom_snapshot`/`waitForNetworkIdle`, and compare latency vs `--osa-worker`.
5. **Harden `eval` direct DOM-ref/WebMCP calls & `click_index` dialog context — Owner: Agent.** Why: minor review notes flagged that `ChromeBridge.validateJS` does not block `window.__agyDomRefs` or `navigator.modelContext.callTool` inside `eval`, `click_index` passes `dialogContext: nil` to `destructiveActionReason`, and `webmcp_call` checks only `toolName`. First action: add targeted deny tokens in `validateJS` and inspect nearest dialog/container text in `inspectDomIndexScript`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Keep `agy-cu` or rename to `Axle` / `Pitlane` / `Tandem` (keeping alias for one release)? | Founder | Repo rename / v3.x announcement |
| Add verb-prefix phrases (`Click to Delete`, `Save & Post`, `Proceed to Buy`) to `Policy.firstWordActionRegex`? | Founder | Destructive-gate precision |

## Deferred findings from review

- `ChromeBridge.validateJS` allowing direct `window.__agyDomRefs` / `navigator.modelContext.callTool` inside `cu_chrome(eval)` (low/hardening): requires careful token normalization to avoid blocking legitimate page JS; deferred out of v3.3.0 closeout.
- `click_index` passing `dialogContext: nil` and `webmcp_call` checking only `toolName` (low): acceptable for v3.3.0; `click_index` and `webmcp_call` already enforce `CONFIRM_REQUIRED` on destructive labels/names and `DOM_HASH_MISMATCH`.
- `repro_js_bypasses.sh` Python unescape quirk on `escId` (nit): Swift runtime emits valid `id.replace(/\\/g, "\\\\")`.

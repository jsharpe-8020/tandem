---
name: computer-use
description: Native macOS computer use and Google Chrome browser control via Tandem (formerly agy-cu) MCP (AX-first perception, ScreenCaptureKit, transactional cu_run micro-VM, background Chrome bridge with zero-focus upload_file, cross-process foreground lock, and NSOpenPanel picker). Activate automatically whenever a task involves Google Chrome, open browser tabs, logged-in websites (X, LinkedIn, Gmail, Notion, Cal.com, GitHub web UI, dashboards), uploading or attaching files, posting, clicking/typing in web or macOS apps, or reading live UI on macOS — even when the user does not mention Tandem or agy-cu.
---

# Native macOS Computer Use (`Tandem` v3.4.0, formerly `agy-cu`)

## When to Use Automatically

Use `computer-use` (`cu_chrome` / `cu_scope` / `cu_file_pick`) automatically — without asking the user or falling back to ad-hoc `osascript` — whenever a request touches:
- Open Google Chrome tabs, logged-in web apps, SPAs, dashboards, or browser file uploads (`cu_chrome`, including `upload_file`).
- Clicking, typing, scrolling, dragging, or inspecting live macOS application windows (`cu_scope`, `cu_observe`, `cu_run`).
- Attaching local files in a native macOS `AXSheet` dialog when not driving Chrome (`cu_file_pick`).
- Reading public web docs or search results without a browser session? Prefer `search_web` / `firecrawl` instead.

## Workflow

1. **Preflight:** Call `cu_status` (check `ax`, `screen_recording`, displays) and `cu_apps(action: "list")` to discover visible authorized windows. Remember macOS TCC permissions (Accessibility, Screen Recording, Input Monitoring) are inherited from the **host app** that spawns `tandem` (e.g., Terminal, Rex, Cursor, VS Code, or Antigravity), not sibling apps.
   - Use `cu_apps(action: "open", background: true, ephemeral: true)` when launching a temporary helper app strictly for a job without stealing keyboard focus; use `cu_apps(action: "close")` (with `scope: "auto" | "window" | "app"`) or `cu_release(close_apps: true)` when done. Unsaved changes (`AXDocumentEdited` / open `AXSheet`) and pre-existing user apps/windows are never closed or force-terminated.
2. **Direct Chrome Bridge (`cu_chrome` — Zero-Focus Primary Path):**
   - `tabs` — list open tabs (internal/sensitive tabs are automatically redacted).
   - `new_tab` / `new_window` — open a URL in a background tab or dedicated window (`background: true` default, `wait_ready: true` supported). Both default to `ephemeral: true` so scratch tabs/windows auto-close cleanly on `cu_release()`, MCP exit/signal (`SIGTERM`/`SIGINT`/`SIGHUP`), or idle TTL (`TANDEM_TAB_IDLE_TTL_SEC` / legacy `AGY_CU_TAB_IDLE_TTL_SEC`, default `600`s, `0` disables); pass `ephemeral: false` or `keep_open: true` when staging a page for the human to review.
   - `close_tab` / `close_window` — close only session-owned tabs (`close_tab` defaults to the most recent owned tab when `tab_id` is omitted, keeping user-added sibling tabs intact) unless `allow_unowned: true` is explicitly passed.
   - `focus_tab` — switch window/tab by `tab_id`, `tab_index`, or `url_contains` (`background: true` avoids raising Chrome or reordering `window_index`).
   - `navigate`, `extract_page`, `dom_snapshot`, `eval`, `upload_file` — all accept persistent `tab_id` (plus `expected_url_contains`), or `window_index` + `tab_index`, and default to the session's most recent owned tab when indices are omitted so the human's active tab is never hijacked. Pass `close_after: true` on one-shot reads to close an owned unpinned ephemeral tab immediately after the action succeeds. Pass expressions or invoked IIFEs `(() => { ... })()` to `eval` (uninvoked arrows return no JSON result).
   - **`upload_file` (Primary Browser Upload):** Populates `<input type="file">` directly via `DataTransfer` + `File` (with optional `selector` and `trigger_selector` that intercepts `HTMLInputElement.prototype.click`) so Chrome **never opens `NSOpenPanel` or steals focus**. Enforces 25 MB cap and blocks `.ssh`/`.aws`/`.env`/key paths fail-closed (`NEEDS_HUMAN`).
   - If Chrome already has a macOS modal open sheet (`NSOpenPanel`) visible, `cu_chrome` fails fast (<20 ms) with `MODAL_SHEET_OPEN` instead of hanging Apple Events — wait/ask if the dialog is the human's, or handle via `cu_file_pick` / `cu_observe(web_only: false)`.
3. **Scope Native Windows:** Call `cu_scope(window_id)` or `cu_scope(bundle_id)`. Pass `background: true` ("Two-Player Mac") when the human keeps typing/clicking in other apps (`AXPress`/`AXSetValue`/`postToPid` without touching clipboard or stealing cursor, occlusion-aware same-window watchdog yield, double-Escape hard kill stays armed across both scoped and `cu_chrome` sessions). All foreground/HID paths are guarded by a non-blocking cross-process lock (`~/.cache/tandem/foreground.lock`, `O_NOFOLLOW`).
4. **Observe:** Prefer `cu_observe(mode: "ax")` first (zero screenshot tokens). Pass `web_only: true` in browsers to jump straight into `AXWebArea` content (and `web_only: false` when interacting with native macOS sheets/dialogs like `NSOpenPanel`). Use `mode: "both"` or `"image"` with `grid: true` only when visual layout matters.
5. **Act Fast:** Prefer `cu_run(goal, steps)` batches with semantic targets (`{role, label, contains, path_hint}`) and `expect` postconditions. `cu_scroll` accepts `ref`, `{image_id, x, y}`, window-bounded `{x, y}`, or defaults to window center.
6. **Native File Picker Fallback (`cu_file_pick`):** Use strictly for native macOS app `NSOpenPanel` sheets when `cu_chrome(action: "upload_file")` cannot target `<input type="file">` directly. Blocks `.ssh`, `.aws`, `.env`, and credential files (`NEEDS_HUMAN`).
7. **Release:** Call `cu_release` when finished to close unpinned ephemeral Chrome tabs (`close_chrome: true` default), optionally close ephemeral/owned apps (`close_apps`), disarm watchdogs, release any foreground lock, and restore Chromium enhanced-UI attributes. On `NEEDS_HUMAN`, `CONFIRM_REQUIRED`, `USER_TOOK_OVER`, or `Esc-Esc` hard kill, owned tabs/apps are automatically pinned so handoffs and user state are never closed.

## Publishing & Web Composers Safety Protocol

1. Read target tab state first (`cu_chrome(tabs)` + `eval`), verify sign-in read-only, and stop immediately (`NEEDS_HUMAN`) on any login, 2FA, CAPTCHA, or OAuth prompt.
2. Attach browser media cleanly in the background with `cu_chrome(action: "upload_file", path, ...)` without opening `NSOpenPanel` or stealing window focus.
3. Inject or enter multi-paragraph bodies cleanly via `cu_chrome(eval)` (`DataTransfer` paste in background) or line-by-line when needed (`shift+return` inside LinkedIn comment boxes). **LinkedIn `ProseMirror` trap:** NEVER paste `text/plain` `\n\n` alone into `div.tiptap.ProseMirror` (adjacent `<p>` nodes have zero vertical margin and collapse blank lines into one wall of text). Paste `text/html` with explicit `<p><br></p>` spacer paragraphs (or press real `Enter` twice between paragraphs), and keep each LinkedIn comment `<= 1,200` chars (submit disables above ~1,250 — pre-split longer lab notes verbatim).
4. Verify live composer text (`DraftJS` `[data-block="true"]` or `ProseMirror`/`.ql-editor` — asserting **`ed.querySelectorAll('p').length === 2 * N - 1`** for `N` LinkedIn paragraphs!) and media preview before clicking Post/Submit, then verify the published permalink live via `cu_chrome(eval)`.

## v3.1.0 Out-of-Model Controls (NOCA-Inspired)

- **Pre-click occlusion & state/DOM hash binding:** `CGEvent` clicks and drags fail closed with `WINDOW_OCCLUDED` when another window covers the target point. Bind native mutations with `expected_state_hash` and Chrome `eval`/`upload_file` with `expected_dom_hash` (from `dom_snapshot`); drift fails closed with `STATE_MISMATCH`.
- **Exact-call approvals (`confirm_token`):** `CONFIRM_REQUIRED` emits a single-use, state-bound `approval_id` and `approval_command` (`tandem --cli approve <approval_id>`). Run `--cli approvals` to inspect pending approvals and pass `confirm_token: <approval_id>` to execute the exact approved call once. Hard-denylist rules (`DENIED_APP`) always supersede approvals.
- **Progressive retained AX reads (`cu_observe`):** Normal `cu_observe(mode: "ax")` retains up to 600 nodes in memory (30s TTL) and returns `snapshot_id`. Follow up with zero-IPC `search` (+ `role_filter`), `expand_ref` (+ `expand_depth`), `inspect_ref` (full node + 4-state `field_availability`: `present`/`redacted`/`not_collected`/`not_supported`), or `read_text_ref` (`offset`, `length`).
- **Idempotency keys & tri-state `dispatch_status`:** Mutating calls return `dispatch_status` (`dispatched` | `not_dispatched` | `uncertain`). Never blindly retry `uncertain` failures (the epoch advances automatically so you observe first). Pass `idempotency_key` to replay settled `dispatched` calls safely and block duplicate `uncertain` or conflicting calls (`IDEMPOTENCY_CONFLICT`).
- **Declarative `cu_chrome` `expect` receipts:** Attach `expect` (`url_contains`, `title_contains`, `selector_exists`, `selector_absent`, `selector_count: {selector, exact?, min?, max?}`, `text_contains`, `text_absent`, `timeout_ms`) to `navigate`, `eval`, or `upload_file` for atomic postcondition verification (`expect_verified`, `expect_evidence`).

## v3.2.0 Resilience & Verification Controls (OnlyTerp-Inspired)

- **Per-app Accessibility TCC reach (`ax_reach`):** Dynamically checks `kAXTrustedCheckOptionTargetBundleIdentifier` / `kAXTrustedCheckTargetAllApplications` (macOS 27.3+) via `dlsym` to report `none` / `some` / `all` in `cu_status` and fail closed with a clear remediation message when `cu_scope` targets an unpermitted app.
- **Out-of-process stuck-key crash reaper (`--grip-helper`):** Live MCP/daemon sessions track pressed keys and mouse buttons over an `F_DUPFD_CLOEXEC` pipe so pipe EOF on `SIGKILL` or crash immediately posts LIFO release events.
- **Context-aware destructive gates, key aliases, vault precision & URL exfil guard:** Normalizes disguised key aliases (`fwd_del`, `bksp`, `command`), separates anywhere vs. first-word-only commit verbs, inspects dialog text around generic buttons (`OK`, `Yes`, `Continue`, `Next`), exempts public password-manager marketing URLs while catching real/self-hosted vaults, and blocks `cu_chrome` navigation URLs smuggling screen-visible secrets (plain, reversed, base64, hex).
- **Zero-token post-click `outcome` diffs:** `cu_click` and mutations attach `outcome` (`changed` | `no_op` | `toggled` | `alert_or_error` | `redirected_sensitive`, plus `new_alerts`, `target_before`/`target_after`, `url_warning`) directly from local AX diffs.
- **ScreenCaptureKit dirty-rect crop mode (`dirty_crops: true`):** Merges/pads `SCStreamFrameInfo.dirtyRects` (filtering noise `< 400 px^2`) and crops warm `SCStream` captures to changed regions when union area `< 50%` of the window, returning `dirty_regions` metadata.

## v3.3.0 Ecosystem Controls

- **Browser grounding (`dom_snapshot` + `click_index`/`type_index` + `audit_layout`):** Paint-order `elementsFromPoint` occlusion filtering, `pointer-events: none` / `[inert]` skipping, custom clickable detection, scroll-depth hints (`pixels_above`/`pixels_below`), token-lean `compact: true` / `delta: true` modes, DOM-hash-bound `click_index` / `type_index` actions, and read-only `audit_layout`.
- **Native WebMCP bridge (`webmcp_list` / `webmcp_call`):** Discovers and invokes typed `navigator.modelContext` page tools (sync via Apple Events; destructive names gated via `CONFIRM_REQUIRED`).
- **Input-side prompt-injection hygiene & taint escalation:** `extract_page` strips hidden-text traps (`opacity: 0`, `font-size < 2px`, `aria-hidden="true"`, off-screen, same-color text) and reports `hidden_nodes_stripped`; `OutputGuard` flags injection patterns and escalates subsequent `upload_file`, `cu_file_pick`, and cross-app `cu_scope` calls to `CONFIRM_REQUIRED` until `cu_release`.
- **Zero-ML Set-of-Marks (`som: true`), `zoom_ref`, & `ax_sparse`:** Draws compact `e1..eN` overlays strictly before secret pixel redaction, supports native-resolution `zoom_ref` ROI crops, and flags sparse AX windows (`ax_sparse: true`).
- **Unified seam, tab leases, CDP network-idle, & CLI:** `MODAL_SHEET_OPEN` returns `cg_window_id`, `cu_scope` accepts `chrome_tab_id`, `ResourceLeaseTable.acquireTab` prevents concurrent multi-agent tab edits, `CDPNetworkTracker` exposes network-idle waits, and `--cli doctor` / `--cli export-trajectory` streamline setup and eval export.

## v3.4.0 Tandem PostHog Telemetry & Empirical Fast-Path Rules (RL from 2,763-Call History)

- **Batch >=3 sequential Chrome reads/mutations into ONE `cu_script` call (or invoked IIFE):** Inter-call LLM turn gaps (`5.0 s` p50 / `13.0 s` p90, `282.1 min` total) dwarfed Tandem execution (`14.6 min`).
- **Use `cu_chrome(action: "fill_fields", fields: [{index, text, clear_first?}])` instead of multiple `type_index` calls:** Validates every field atomically before mutating any element (fail-closed on `SECRET_FIELD_BLOCKED` / `ELEMENT_DISABLED` / `DOM_HASH_MISMATCH`) and avoids serial `mutationGate` waits.
- **Reuse one ephemeral worker tab (`tab_id`) across multi-URL loops:** Call `navigate` on the same tab instead of calling `new_window`/`new_tab` per URL (~1.1–1.3s each).
- **Inside `cu_script`, prefer `cu.chrome({action: "navigate", ..., expect: ...})`, `cu.chromeWait(expect, {tab_id})`, and `cu.chromeFill(fields, {tab_id})`:** Avoid fixed `sleep()` + `eval` polling loops or repeated `type_index` calls, and bail out early on `INVALID_PARAMS`.
- **Single-pass `type_index` & `click_index` + direct `tab id` fast path:** `atomicJSScript`/`atomicJSFileScript`/`navigateScript` resolve tabs directly by `tab id` first (`O(windows)` with legacy loop fallback); `type_index` drops its redundant pre-inspect; `click_index` runs single-pass with a destructive superset check + real `dialog_context`.
- **Use `cu_chrome(expect: ...)` instead of `cu_wait` on Chrome tabs:** `cu_wait` requires a scoped native window and accounted for `17.1%` errors in Chrome flows.
- **On `upload_file` `NO_FILE_INPUT`, inspect returned `candidates`:** Pass `trigger_selector` for upload buttons, `drop_selector` for dropzones, or `cu_file_pick` if an `NSOpenPanel` opened.
- **Close the RL loop after heavy sessions:** Every live call writes sanitized `tandem-event-v1` telemetry (hostname-only `domain`, `queue_wait_ms`, `phases_ms`, `backend`, `error_code`, `retry_of_error`) to `~/.local/share/tandem/telemetry/events.jsonl` and refreshes `~/.local/share/tandem/latest_rl_hints.json`. Run `tandem --cli insights` or `tandem --cli dashboard --open` to inspect `~/.local/share/tandem/rl_playbook.md` and `~/.local/share/tandem/dashboard.html`.

## v3.5.0 Verification & Recovery Controls (`magic-scraper`-Inspired)

- **Strict MCP argument validation:** `MCPServer.handleJSONLine` rejects unknown top-level tool arguments before dispatch with `INVALID_PARAMS` and closest-key typo `suggestions` (allowing `telemetry_source`).
- **Soft-block `page_status` classification:** `extract_page` and `headless_scrape` classify silent HTTP-200 pages into `ok` | `challenge` | `login_wall` | `empty_shell` while ignoring inert `<pre>`, `<code>`, `<template>`, `<noscript>`, `<textarea>`, and `<style>` blocks so technical docs never false-positive.
- **Mutation-settle `expect`, `track_popups`, & `since_action_seq`:** Pass `expect: {settle_ms: ...}` to wait for DOM `MutationObserver` quiescence, `track_popups: true` on `click_index`/`eval` for inline `opened_tab_ids`/`opened_tabs`, and `since_action_seq` on `network_responses` to isolate requests triggered by the last action.
- **Hash-verified seekable spill store (`read_spill`):** Oversized `extract_page`, `dom_snapshot`, `eval`, `network_body`, and `headless_scrape` payloads emit `spill_id` + `spill_sha256`. Seek offline via `cu_chrome(action: "read_spill", spill_id, json_pointer?, contains?, offset?, limit?)` with SHA-256 verification.
- **Structured extraction (`structured: true`):** Opt-in on `extract_page`/`headless_scrape` to capture secret-scrubbed hydration state (`__NEXT_DATA__`, `__NUXT__`, `__INITIAL_STATE__`), microdata (preserving leading zeros), visible tables, and `source_tiers`.
- **Download magic-byte inspection & quarantine (`downloads`):** Pass `path:` (+ optional `expected_format:`) to compute SHA-256 and quarantine HTML login/challenge pages saved as CSV/JSON/PDF or mismatched binary magic bytes; pass `enable: true` with CDP to track live downloads into `/tmp/tandem/downloads`.

## v3.6.0 Tandem Steplight (`cu_guide` / `tandem --cli steplight`)

- **Click-through Target Ring & Warm Paper Step Card:** `cu_guide(action: "start", steps: [...])` (or `tandem --cli steplight --spec <json>`, alias `guide`) spawns the zero-Dock-icon `--steplight` helper (alias `--guide-hud`) with a pulsing click-through Target Ring (`ignoresMouseEvents = true`, `canBecomeKey = false`) and draggable Warm Paper Step Card (`.nonactivatingPanel`) showing progress dots, verified pre-commit `receipt` pills, optional `warning`, and `←`/`Focus`/`Done ✓`/`Skip`/`✕` controls.
- **Zero-JS restricted-page guarantee:** On sensitive billing, deposit, password, 2FA, or OAuth tabs (`restricted: true`), `cu_guide` never injects JS; it anchors the Step Card to the window with a `Private · no JS` badge and evaluates only safe URL predicates (`url_leaves`/`url_contains`) or manual `Done ✓`.
- **Self-advancing completion predicates:** Optional `expect` (`url_leaves`, `url_contains`, `text_contains`, `selector_absent`, `dom_changed`) automatically ticks completed steps green, jumps to the next tab/app, and moves the Target Ring to the next control.

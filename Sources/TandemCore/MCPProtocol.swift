import Foundation

/// MCP tool schema profile controlling prompt token footprint.
public enum MCPToolProfile: String, Sendable {
    case full
    case minimal

    public static func fromEnvironment() -> MCPToolProfile {
        let raw = (TandemEnv.get("TANDEM_PROFILE", legacy: "AGY_CU_PROFILE") ?? "full").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return MCPToolProfile(rawValue: raw) ?? .full
    }
}

/// Stdio JSON-RPC 2.0 MCP Server implementation with zero external dependencies.
public final class MCPServer: @unchecked Sendable {
    public static let protocolVersion = "2024-11-05"
    public static let serverName = "tandem"
    public static let serverVersion = "3.6.1"

    public static let minimalToolNames: Set<String> = [
        "cu_observe",
        "cu_script",
        "cu_chrome",
        "cu_release"
    ]

    public static let serverInstructions = """
        Tandem v3.4 rules:
        - Browser vs native routing: Chrome web pages -> cu_chrome (tabs/new_tab/new_window/extract_page/dom_snapshot/click_index/type_index/fill_fields/eval/webmcp_list/webmcp_call/audit_layout/upload_file/console_errors/network_errors). Native apps/sheets -> cu_observe/cu_scope (accepts `chrome_tab_id`).
        - Window IDs: cu_apps(list) -> CGWindowID (`window_id`). cu_chrome -> `chrome_window_id`/`tab_id` + `cg_window_id` on tabs/new_window/MODAL_SHEET_OPEN. Never pass `chrome_window_id` to cu_scope.
        - Isolation: use new_window(background:true) or `tab_id` (don't hijack active tab).
        - cu_chrome(eval): single sync JS expression or invoked IIFE `(() => { ... })()` (uninvoked arrows serialize to nothing via JSON.stringify). Cookie/storage/network/`prototype` blocked; pass prose/data via `args`.
        - Fast paths: batch >=3 sequential Chrome reads/checks in one cu_script or IIFE; use `fill_fields` for multi-field forms; use `cu_chrome(expect:...)` instead of `cu_wait` on Chrome tabs.
        - Controls: `expected_state_hash`/`expected_dom_hash`, retained AX reads, `idempotency_key`+`dispatch_status`, `expect` receipts, `confirm_token` (`tandem --cli approve <id>`).
        - v3.2–3.4: `ax_reach`, `--grip-helper`, `outcome` diffs, `dirty_crops:true`, `dom_snapshot` `compact`/`delta`, `webmcp_*`, `audit_layout`, hidden-text scrubbing+taint, `som:true`, `zoom_ref`, `--cli doctor|insights|dashboard|export-trajectory`.
        - Menus: `include_menus:true`. Watchdog: untagged input trips USER_TOOK_OVER; use `background:true`. Call cu_release().
        """

    private let session: CUSession
    public let profile: MCPToolProfile
    private let cancelLock = NSLock()
    private var inFlightTasks: [String: Task<CUSession.ToolResponse, Never>] = [:]

    public init(session: CUSession = CUSession(), profile: MCPToolProfile = .full) {
        self.session = session
        self.profile = profile
    }

    public static func toolDefinitions(profile: MCPToolProfile) -> [[String: Any]] {
        let all = toolDefinitions
        guard profile == .minimal else { return all }
        return all.compactMap { def -> [String: Any]? in
            guard let name = def["name"] as? String, minimalToolNames.contains(name) else {
                return nil
            }
            var compact = def
            // Strip verbose prose in minimal mode while preserving every property name, type, enum, and required constraint.
            switch name {
            case "cu_observe":
                compact["description"] = "Observe scoped window (ax, image, ocr, both)."
            case "cu_script":
                compact["description"] = "Run sandboxed JSC script with cu.* (all 17 tools)."
            case "cu_chrome":
                compact["description"] = "Direct Chrome bridge (tabs, nav, extract, eval, upload, errors)."
            case "cu_release":
                compact["description"] = "Release session and clean up ephemeral resources."
            default:
                break
            }
            if var schema = compact["inputSchema"] as? [String: Any],
               let props = schema["properties"] as? [String: Any] {
                var slimProps: [String: Any] = [:]
                for (k, v) in props {
                    if var propDict = v as? [String: Any] {
                        propDict.removeValue(forKey: "description")
                        slimProps[k] = propDict
                    } else {
                        slimProps[k] = v
                    }
                }
                schema["properties"] = slimProps
                compact["inputSchema"] = schema
            }
            return compact
        }
    }

    private static func requestKey(for id: Any) -> String {
        if let n = id as? NSNumber { return "n:\(n.stringValue)" }
        if let s = id as? String { return "s:\(s)" }
        return "\(id)"
    }

    public func cancelRequest(id: Any) {
        let key = Self.requestKey(for: id)
        cancelLock.lock()
        let task = inFlightTasks[key]
        cancelLock.unlock()
        guard let task else { return }
        session.requestCancel()
        task.cancel()
    }

    public static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "cu_status",
                "description": "Report live Accessibility and Screen Recording permissions, active degradation tier, connected displays, frontmost app, and current scoped session state.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any]
                ]
            ],
            [
                "name": "cu_apps",
                "description": "List visible on-screen windows, open a permitted application (with optional zero-focus background launch and ephemeral lifecycle tracking), or safely close session-owned windows/apps without endangering unsaved work.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["list", "open", "close"], "description": "List windows, launch an allowed app, or close an owned window/app."],
                        "bundle_id": ["type": "string", "description": "Bundle identifier (for open or close)."],
                        "app_name": ["type": "string", "description": "Application display name for open."],
                        "pid": ["type": "integer", "description": "Target PID for close."],
                        "window_id": ["type": "integer", "description": "Target CGWindowID for close."],
                        "background": ["type": "boolean", "description": "For open: launch without activating or stealing foreground focus (default true)."],
                        "ephemeral": ["type": "boolean", "description": "For open: mark app/windows opened strictly for this job so cu_release closes them automatically if clean (default false)."],
                        "scope": ["type": "string", "enum": ["auto", "window", "app"], "description": "For close: 'auto' closes owned windows if app was pre-existing or has user windows, else quits clean fresh launch."],
                        "allow_unowned": ["type": "boolean", "description": "For close: permit closing an app/window not opened by this session (default false; fail-closed)."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_scope",
                "description": "Bind the session to a single permitted window (by window_id or bundle_id), arm the human-takeover watchdog, and capture an initial AX snapshot.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer", "description": "Target macOS CGWindowID from cu_apps(action:'list') (or cg_window_id from cu_chrome new_window). Do NOT pass chrome_window_id."],
                        "chrome_tab_id": ["type": "integer", "description": "Optional persistent Chrome tab_id to auto-resolve its owning macOS CGWindowID."],
                        "bundle_id": ["type": "string", "description": "Fallback bundle_id to pick the frontmost/first window."],
                        "focus": ["type": "boolean", "description": "Bring window to front (default true; forced false when background=true)."],
                        "background": ["type": "boolean", "description": "Enable Claude-style Background Coexistence Mode: drive the target window via AX/postToPid without moving your cursor or aborting when you click/type in other apps."],
                        "send_to_back": ["type": "boolean", "description": "If target window is currently frontmost, tuck it behind the next visible window/app before scoping (implies background:true, focus:false)."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved taint-escalated CONFIRM_REQUIRED call."],
                        "read_only": ["type": "boolean", "description": "When true, lock the session to read-only inspection (blocks mutating native tools and Chrome actions with READ_ONLY_BLOCKED)."]
                    ]
                ]
            ],
            [
                "name": "cu_observe",
                "description": "Observe the scoped window via AX semantic tree (primary, emits stable refs e1..eN), window/ROI ScreenCaptureKit image (with secret fields blacked out and optional coordinate grid), Apple Vision OCR, or both.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mode": ["type": "string", "enum": ["ax", "image", "ocr", "both"], "description": "Observation channel (default 'ax')."],
                        "window_id": ["type": "integer", "description": "Optional macOS CGWindowID from cu_apps(action:'list') to scope before observing (do NOT pass chrome_window_id)."],
                        "image_id": ["type": "string", "description": "Prior image_id when zooming into a pixel region."],
                        "region": [
                            "type": "array",
                            "items": ["type": "number"],
                            "description": "Zoom ROI [x, y, width, height] in image_id pixels (or window points if image_id omitted)."
                        ],
                        "query": ["type": "string", "description": "Case-insensitive filter over AX role/title/value."],
                        "max_nodes": ["type": "integer", "description": "Max AX nodes to emit (default 150, max 400)."],
                        "verbose": ["type": "boolean", "description": "Include non-interactive labelled AX containers."],
                        "grid": ["type": "boolean", "description": "Overlay a coordinate ruler grid in returned image pixel space."],
                        "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image encoding (default jpeg)."],
                        "inline_image": ["type": "boolean", "description": "Attach MCP image content block alongside image_path (default true)."],
                        "enable_enhanced_ui": ["type": "boolean", "description": "Set AXEnhancedUserInterface for Chromium/Electron apps."],
                        "web_only": ["type": "boolean", "description": "Jump straight into AXWebArea web content (skipping browser toolbar chrome) with deeper DOM traversal."],
                        "diff": ["type": "boolean", "description": "Return only incremental AX tree changes (+added/~changed/-removed) since the prior snapshot of this window (falls back to full tree on first read)."],
                        "include_menus": ["type": "boolean", "description": "Also walk the application's native macOS AXMenuBar items so menus can be inspected and triggered in the background."],
                        "cache": ["type": "boolean", "description": "Allow AXObserver-gated snapshot reuse (<250ms, zero new notifications, zero mutations; default true)."],
                        "snapshot_id": ["type": "string", "description": "Retained snapshot ID for zero-IPC progressive reads."],
                        "search": ["type": "string", "description": "Ranked search over retained snapshot nodes."],
                        "role_filter": ["type": "string", "description": "Optional role filter for retained search."],
                        "expand_ref": ["type": "string", "description": "Expand descendants of ref from retained snapshot."],
                        "expand_depth": ["type": "integer", "description": "Max relative depth for expand_ref (default 2)."],
                        "inspect_ref": ["type": "string", "description": "Inspect full untruncated node and 4-state field availability."],
                        "read_text_ref": ["type": "string", "description": "Slice text from retained non-secret ref."],
                        "offset": ["type": "integer", "description": "Offset for retained search/read_text_ref."],
                        "limit": ["type": "integer", "description": "Page size for retained search/expand_ref."],
                        "length": ["type": "integer", "description": "Max chars for read_text_ref (default 4096)."],
                        "dirty_crops": ["type": "boolean", "description": "Crop warm capture to changed dirty rects (<50% area)."],
                        "som": ["type": "boolean", "description": "Overlay zero-ML Set-of-Marks (e1..eN) ref badges on image captures (non-secret elements only, drawn before secret black-out)."],
                        "zoom_ref": ["type": "string", "description": "Optional AX ref to crop the capture ROI around at native resolution."],
                        "zoom_pad": ["type": "number", "description": "Padding points around zoom_ref ROI (default 24, range 0..200)."]
                    ]
                ]
            ],
            [
                "name": "cu_click",
                "description": "Click an AX ref (tries direct AXPress first, then CGEvent fallback) or an exact {image_id, x, y} pixel point from the latest image. Returns post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string", "description": "Target AX ref from cu_observe (preferred)."],
                        "image_id": ["type": "string", "description": "Latest image_id when clicking by pixel."],
                        "x": ["type": "number", "description": "Pixel X inside image_id."],
                        "y": ["type": "number", "description": "Pixel Y inside image_id."],
                        "button": ["type": "string", "enum": ["left", "right", "middle"]],
                        "count": ["type": "integer", "description": "Click count 1..3 (default 1)."],
                        "mods": ["type": "array", "items": ["type": "string"], "description": "Modifiers: cmd, shift, opt, ctrl."],
                        "prefer_ax": ["type": "boolean", "description": "Use AXPress before CGEvent (default true)."],
                        "ax_action": ["type": "string", "description": "Invoke a specific advertised AX action on ref (e.g. 'AXShowMenu', 'AXIncrement', 'AXDecrement', 'AXConfirm', 'AXCancel') without HID mouse movement."],
                        "relative": ["type": "boolean", "description": "Interpret x and y as normalized 0..999 thousandths of the scoped window width/height (works after AX observe without an image_id)."],
                        "dry_run": ["type": "boolean", "description": "Validate target, risk_tier, and all safety checks without clicking."],
                        "expected_state_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if UI state_hash drifted."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ]
                ]
            ],
            [
                "name": "cu_type",
                "description": "Type text into a target AX ref or the focused element (auto tries verified AXSetValue, then Unicode CGEvent keys or clipboard-preserving paste). Always blocks AXSecureTextField/secret fields.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Text to enter."],
                        "ref": ["type": "string", "description": "Optional AX ref to focus/target."],
                        "mode": ["type": "string", "enum": ["auto", "set_value", "keys", "paste"]],
                        "clear_first": ["type": "boolean", "description": "Select-all and delete before typing."],
                        "dry_run": ["type": "boolean", "description": "Validate target, secret-field policy, and risk_tier without typing."],
                        "expected_state_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if UI state_hash drifted."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "cu_key",
                "description": "Send a keyboard shortcut or key press (e.g. 'cmd+s', 'return', 'escape', 'cmd+shift+p') to the scoped window and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "combo": ["type": "string", "description": "Key combination like 'cmd+s' or 'return'."],
                        "repeat": ["type": "integer", "description": "Repeat count 1..20 (default 1)."],
                        "dry_run": ["type": "boolean", "description": "Validate key combo, destructive policy, and risk_tier without pressing keys."],
                        "expected_state_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if UI state_hash drifted."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ],
                    "required": ["combo"]
                ]
            ],
            [
                "name": "cu_scroll",
                "description": "Scroll at a target AX ref, {image_id, x, y}, window-bounded {x, y}, or scoped window center and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string"],
                        "image_id": ["type": "string"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "relative": ["type": "boolean", "description": "Interpret x and y as 0..999 thousandths of the scoped window bounds."],
                        "dx": ["type": "integer", "description": "Horizontal scroll pixels."],
                        "dy": ["type": "integer", "description": "Vertical scroll pixels (negative scrolls down, default -240)."]
                    ]
                ]
            ],
            [
                "name": "cu_drag",
                "description": "Drag from one AX ref or image pixel coordinate to another within the scoped window and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "from_ref": ["type": "string"],
                        "from_image_id": ["type": "string"],
                        "from_x": ["type": "number"],
                        "from_y": ["type": "number"],
                        "to_ref": ["type": "string"],
                        "to_image_id": ["type": "string"],
                        "to_x": ["type": "number"],
                        "to_y": ["type": "number"],
                        "relative": ["type": "boolean", "description": "Interpret from_x/from_y and to_x/to_y as 0..999 thousandths of the scoped window bounds."],
                        "duration_ms": ["type": "integer"],
                        "expected_state_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if UI state_hash drifted."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ]
                ]
            ],
            [
                "name": "cu_wait",
                "description": "Poll the scoped window's AX tree until text appears, a ref appears/disappears, the window title matches, or UI settles (idle_ms), avoiding fixed sleeps.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string"],
                        "ref_exists": ["type": "string"],
                        "ref_gone": ["type": "string"],
                        "window_title_contains": ["type": "string"],
                        "idle_ms": ["type": "integer"],
                        "timeout_ms": ["type": "integer"],
                        "poll_ms": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "cu_run",
                "description": "Execute a transactional multi-step micro-program locally at OS speed with event-driven AXObserver waits, per-step safety invariants, post-step expect predicates, single-payload failure recovery, and speculative plan caching by (bundle_id, state_hash, goal).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "goal": ["type": "string", "description": "Optional goal label for speculative plan caching/replay."],
                        "cache_mode": ["type": "string", "enum": ["auto", "replay_only", "bypass"], "description": "Plan cache policy (default 'auto')."],
                        "recipe": ["type": "string", "description": "Optional saved recipe name to expand into steps."],
                        "recipe_save": ["type": "string", "description": "Optional recipe name to persist on successful execution."],
                        "params": ["type": "object", "description": "Optional template parameters for recipe expansion/saving."],
                        "include_menus": ["type": "boolean", "description": "Also walk the application's native macOS AXMenuBar items during cu_run (auto-enabled when any step targets MenuBarItem or MenuItem)."],
                        "expected_state_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if UI state_hash drifted."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."],
                        "steps": [
                            "type": "array",
                            "description": "Ordered UI steps (action: click|type|key|scroll|wait|assert) with ref or semantic target {role,label,contains,path_hint} and optional expect predicate.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "action": ["type": "string", "enum": ["click", "type", "key", "scroll", "wait", "assert"]],
                                    "ref": ["type": "string"],
                                    "target": [
                                        "type": "object",
                                        "properties": [
                                            "role": ["type": "string"],
                                            "label": ["type": "string"],
                                            "contains": ["type": "string"],
                                            "path_hint": ["type": "string"]
                                        ]
                                    ],
                                    "image_id": ["type": "string"],
                                    "x": ["type": "number"],
                                    "y": ["type": "number"],
                                    "button": ["type": "string"],
                                    "count": ["type": "integer"],
                                    "mods": ["type": "array", "items": ["type": "string"]],
                                    "prefer_ax": ["type": "boolean"],
                                    "text": ["type": "string"],
                                    "mode": ["type": "string"],
                                    "clear_first": ["type": "boolean"],
                                    "combo": ["type": "string"],
                                    "repeat": ["type": "integer"],
                                    "dx": ["type": "integer"],
                                    "dy": ["type": "integer"],
                                    "expect": [
                                        "type": "object",
                                        "properties": [
                                            "text": ["type": "string"],
                                            "value_equals": ["type": "string"],
                                            "ref_exists": ["type": "string"],
                                            "ref_gone": ["type": "string"],
                                            "title_contains": ["type": "string"],
                                            "timeout_ms": ["type": "integer"]
                                        ]
                                    ]
                                ],
                                "required": ["action"]
                            ]
                        ]
                    ]
                ]
            ],
            [
                "name": "cu_chrome",
                "description": "Direct Chrome browser bridge (Tier 2): list/focus/open/close background tabs or dedicated windows (tracking session provenance so ephemeral scratch tabs auto-close on cu_release), navigate to https/http URLs, extract structured content, capture redacted DOM snapshots, run synchronous JS, or upload files without NSOpenPanel.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["tabs", "focus_tab", "send_to_back", "new_tab", "new_window", "navigate", "dom_snapshot", "extract_page", "eval", "click_index", "type_index", "fill_fields", "webmcp_list", "webmcp_call", "audit_layout", "upload_file", "close_tab", "close_window", "console_errors", "network_errors", "network_responses", "network_body", "headless_scrape", "read_spill", "downloads"], "description": "Chrome bridge action."],
                        "window_index": ["type": "integer", "minimum": 1, "description": "1-based Chrome window index (works across focus_tab, new_tab, navigate, dom_snapshot, extract_page, eval, upload_file to avoid stealing focus)."],
                        "tab_index": ["type": "integer", "minimum": 1, "description": "1-based tab index within window (works across focus_tab, navigate, dom_snapshot, extract_page, eval, upload_file without switching active tab)."],
                        "tab_id": ["type": "integer", "minimum": 1, "description": "Persistent Chrome tab_id from tabs/new_tab/new_window (immune to window z-order shifts or tab insertions). For close_tab, defaults to most recent owned tab when omitted."],
                        "chrome_window_id": ["type": "integer", "minimum": 1, "description": "Persistent Chrome AppleScript window ID for cu_chrome(close_window) ONLY — not a macOS CGWindowID for cu_scope/cu_observe."],
                        "expected_url_contains": ["type": "string", "description": "Optional fail-closed guard asserting the resolved tab URL contains this substring before acting."],
                        "url_contains": ["type": "string", "description": "Case-insensitive substring matching accessible tab URL or title (for focus_tab)."],
                        "background": ["type": "boolean", "description": "When true on focus_tab, new_tab, or new_window, preserves active tab/window focus without raising Chrome."],
                        "send_to_back": ["type": "boolean", "description": "Tuck the target Chrome window behind another window/app before executing the action (no-op if already in background)."],
                        "ephemeral": ["type": "boolean", "description": "For new_tab/new_window: auto-close when cu_release completes (default true; pass false to leave open for the human)."],
                        "keep_open": ["type": "boolean", "description": "Alias for ephemeral: false when set to true (keeps tab/window open past cu_release)."],
                        "close_after": ["type": "boolean", "description": "For navigate, dom_snapshot, extract_page, eval, or upload_file: immediately close an owned unpinned ephemeral tab once the action succeeds (default false)."],
                        "allow_unowned": ["type": "boolean", "description": "For close_tab/close_window: permit closing tabs/windows not opened by this session (default false)."],
                        "force": ["type": "boolean", "description": "For close_tab: bypass user-navigated/user-viewing skip checks for an explicitly targeted close (still respects allow_unowned)."],
                        "url": ["type": "string", "description": "Explicit http:// or https:// URL (required for navigate, new_tab, and new_window)."],
                        "wait_ready": ["type": "boolean", "description": "When navigating or opening new_tab/new_window, wait until document.readyState === 'complete' before returning."],
                        "timeout_ms": ["type": "integer", "minimum": 500, "maximum": 30000, "description": "Wait timeout in ms for wait_ready (default 8000)."],
                        "js": ["type": "string", "description": "Single synchronous JS expression or invoked IIFE (() => { ... })() (required for eval; multi-statement blocks and cookie/storage/network/prototype tokens are blocked)."],
                        "max_elements": ["type": "integer", "minimum": 10, "maximum": 300, "description": "Max visible interactive DOM elements to return in dom_snapshot (default 120, range 10..300)."],
                        "compact": ["type": "boolean", "description": "For dom_snapshot: return compact one-line dom_lines instead of verbose element dicts."],
                        "delta": ["type": "boolean", "description": "For dom_snapshot: return only newly surfaced elements (or unchanged:true) vs prior snapshot of this tab."],
                        "query": ["type": "string", "description": "For dom_snapshot: case-insensitive filter over element label/role/tag/href/name/id (preserves original index and dom_hash)."],
                        "index": ["type": "integer", "minimum": 0, "description": "Element index from the latest dom_snapshot for click_index/type_index."],
                        "text": ["type": "string", "description": "Text to enter for type_index (secret fields blocked)."],
                        "clear_first": ["type": "boolean", "description": "For type_index: replace existing value (default true)."],
                        "fields": [
                            "type": "array",
                            "description": "Batch form fields for fill_fields (max 50): [{index, text, clear_first?}].",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "index": ["type": "integer", "minimum": 0],
                                    "text": ["type": "string"],
                                    "clear_first": ["type": "boolean"]
                                ],
                                "required": ["index", "text"]
                            ]
                        ],
                        "tool_name": ["type": "string", "description": "WebMCP tool name for webmcp_call."],
                        "tool_args": ["type": "object", "description": "JSON arguments object for webmcp_call."],
                        "path": ["type": "string", "description": "Local non-sensitive file path to populate into Chrome <input type=\"file\"> (required for upload_file)."],
                        "selector": ["type": "string", "description": "Optional CSS selector for target <input type=\"file\"> (searched across document and open Shadow DOM)."],
                        "trigger_selector": ["type": "string", "description": "Optional CSS selector for upload button/trigger to click while intercepting HTMLInputElement.prototype.click so Chrome never opens NSOpenPanel."],
                        "drop_selector": ["type": "string", "description": "Optional CSS selector for a drag-and-drop upload zone to receive synthetic dragenter/dragover/drop events with a File DataTransfer."],
                        "expected_dom_hash": ["type": "string", "description": "Fail closed (STATE_MISMATCH) if Chrome dom_hash changed before eval/upload_file."],
                        "args": ["description": "Optional JSON data (object, array, string, number, bool; max 128 KB) bound as 'args' inside cu_chrome(action:'eval') without triggering JS token filters on prose/text."],
                        "expect": ["type": "object", "description": "Optional postcondition receipt (url_contains, title_contains, selector_exists, selector_absent, selector_count {selector, exact?, min?, max?}, text_contains, text_absent, settle_ms, timeout_ms)."],
                        "clean": ["type": "boolean", "description": "For extract_page: strip nav/header/footer/chat widgets and extract og_title/json_ld (default true)."],
                        "structured": ["type": "boolean", "description": "For extract_page/headless_scrape: extract hydration state, microdata, and visible tables with source tiers."],
                        "track_popups": ["type": "boolean", "description": "For click_index/eval: diff tabs before/after and emit opened_tab_ids/opened_tabs."],
                        "since_action_seq": ["type": "integer", "minimum": 0, "description": "For network_responses: filter to requests started at or after action_seq."],
                        "spill_id": ["type": "string", "description": "For read_spill: spill receipt ID from a truncated payload."],
                        "json_pointer": ["type": "string", "description": "For read_spill: RFC 6901 JSON Pointer (e.g. /props/items)."],
                        "contains": ["type": "string", "description": "For read_spill: case-insensitive filter string."],
                        "offset": ["type": "integer", "minimum": 0, "description": "For read_spill: char or row offset."],
                        "limit": ["type": "integer", "minimum": 1, "description": "For read_spill: max chars or rows to return."],
                        "expected_format": ["type": "string", "description": "For downloads: expected format (csv, pdf, json, etc.) for mismatch quarantine."],
                        "enable": ["type": "boolean", "description": "For downloads: enable CDP download tracking into /tmp/tandem/downloads."],
                        "max_bytes": ["type": "integer", "minimum": 1, "description": "Optional explicit byte cap for extract_page/network_body; throws RESPONSE_TOO_LARGE when exceeded."],
                        "strict_limit": ["type": "boolean", "description": "For network_body: when true, fail with RESPONSE_TOO_LARGE instead of truncating beyond max_bytes."],
                        "read_only": ["type": "boolean", "description": "Hard read-only mode: permits only inspection actions (tabs, extract_page, dom_snapshot, console_errors, network_errors, network_responses, network_body, webmcp_list, audit_layout, read_spill, downloads)."],
                        "request_id": ["type": "string", "description": "CDP requestId for network_body."],
                        "cdp_port": ["type": "integer", "minimum": 1, "maximum": 65535, "description": "Loopback CDP port (default 9222, or 9223 for headless_scrape)."],
                        "filter_url": ["type": "string", "description": "Substring filter for network_responses."],
                        "capture_network": ["type": "boolean", "description": "For headless_scrape: capture passive CDP network responses (default true)."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_file_pick",
                "description": "Attach a local file inside an open macOS NSOpenPanel sheet via sheet-focused Go to Folder (cmd+shift+g) and confirmation button press, avoiding fragile Finder column scrolling.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute or ~-prefixed path to an existing non-sensitive local file."],
                        "confirm_open": ["type": "boolean", "description": "Press the Open/Choose/Upload button once selected (default true)."],
                        "timeout_ms": ["type": "integer", "minimum": 1000, "maximum": 15000, "description": "Max milliseconds to wait for sheet confirmation (default 6000)."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved taint-escalated CONFIRM_REQUIRED call."],
                        "read_only": ["type": "boolean", "description": "When true, lock the session to read-only inspection (blocks mutating native tools and Chrome actions with READ_ONLY_BLOCKED)."]
                    ],
                    "required": ["path"]
                ]
            ],
            [
                "name": "cu_script",
                "description": "Execute a sandboxed JavaScript (JavaScriptCore) control-flow program in-process with direct access to cu.* tools (status, apps, scope, observe, click, act, type, key, scroll, drag, wait, run, chrome, filePick, system, release), inspect(val), and watchdog-checked sleep(ms). Retains globalThis state across calls until reset:true or cu_release(). All safety gates (hard denylist, secret blackout, 19.6ms HID takeover abort, double-Escape kill) remain strictly enforced on every call.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "code": ["type": "string", "description": "JavaScript body (top-level return supported; use globalThis.* to persist state across calls; call inspect(val) to capture outputs)."],
                        "timeout_ms": ["type": "integer", "minimum": 100, "maximum": 60000, "description": "Wall timeout in ms (default 15000, max 60000)."],
                        "max_calls": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Max nested cu.* tool calls allowed inside one script (default 64, max 200)."],
                        "reset": ["type": "boolean", "description": "Reset persistent JavaScriptCore context before running (default false)."],
                        "full_trace": ["type": "boolean", "description": "Return every per-call entry in tool_trace even past 20 calls (default false; compact summary keeps head/tail and all errors)."]
                    ],
                    "required": ["code"]
                ]
            ],
            [
                "name": "cu_system",
                "description": "Execute zero-window reversible macOS system actions (volume, mute, dark mode, media keys) with look/change/final risk tiers and dry_run support. Final-tier actions (log_out, restart, shut_down, sleep_now, erase) always fail closed with CONFIRM_REQUIRED.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["volume_get", "volume_up", "volume_down", "volume_set", "mute_toggle", "dark_mode_get", "dark_mode_toggle", "dark_mode_set", "play_pause", "next_track", "previous_track", "log_out", "restart", "shut_down", "sleep_now", "erase"],
                            "description": "System action to run or check."
                        ],
                        "value": ["type": "string", "description": "For volume_set: integer 0..100. For dark_mode_set: 'on' or 'off'."],
                        "dry_run": ["type": "boolean", "description": "Classify risk_tier and check preconditions without executing."],
                        "confirm_token": ["type": "string", "description": "Single-use approval_id for an approved CONFIRM_REQUIRED call."],
                        "idempotency_key": ["type": "string", "description": "Optional key preventing duplicate dispatch or uncertain replay."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_guide",
                "description": "Tandem Steplight: display a native macOS click-through Target Ring and Warm Paper Step Card guiding the human step-by-step across Chrome tabs or macOS apps with zero focus steal, on-glass pre-commit receipts, zero-JS privacy protection on restricted billing/auth pages, and self-advancing expect predicates.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["start", "status", "next", "stop"],
                            "description": "Steplight session action."
                        ],
                        "steps": [
                            "type": "array",
                            "description": "Ordered step queue for action:'start' (max 25). Each item: {id?, title, instruction, tab_id?, url_contains?, selector?, target_text?, target_label?, app?, bundle_id?, receipt?: string[], warning?, expect?: {url_leaves?, url_contains?, text_contains?, selector_absent?, dom_changed?}}. target_label sets the short callout caption beside the Target Ring; Chrome steps require tab_id or url_contains; macOS app steps anchor the Step Card in manual mode.",
                            "items": ["type": "object"]
                        ],
                        "step_index": ["type": "integer", "minimum": 0, "description": "Optional 0-based step index for action:'next'."],
                        "wait": ["type": "boolean", "description": "For action:'start': block until all steps complete, user stops, or timeout_ms expires (default false)."],
                        "timeout_ms": ["type": "integer", "minimum": 1000, "maximum": 1800000, "description": "Max wait duration in ms when wait:true (default 600000)."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_release",
                "description": "End the active session, disarm the watchdog, close unpinned ephemeral Chrome tabs (and opted-in/requested session-owned apps safely), clear cached transforms, and delete session capture files.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string"],
                        "close_chrome": ["type": "boolean", "description": "Close unpinned ephemeral Chrome tabs opened by this session (default true)."],
                        "close_apps": ["type": "boolean", "description": "Close session-owned apps/windows safely (defaults to ephemeral-only launches when omitted; true closes all unpinned session-owned apps; false skips all)."]
                    ]
                ]
            ]
        ]
    }

    /// Process one raw JSON-RPC line and return an optional JSON response string (nil for notifications).
    public func handleJSONLine(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let req = JSONCodec.parseObject(data) else {
            return makeErrorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid JSON")
        }

        let id = req["id"]
        guard let method = req["method"] as? String else {
            guard let id else { return nil }
            return makeErrorResponse(id: id, code: -32600, message: "Invalid Request: missing method")
        }

        // JSON-RPC notifications have no `id`
        guard let id else {
            if method == "notifications/cancelled" {
                let params = (req["params"] as? [String: Any]) ?? [:]
                if let reqId = params["requestId"] {
                    cancelRequest(id: reqId)
                } else {
                    session.requestCancel()
                }
            }
            return nil
        }

        let params = (req["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiated = requestedVersion ?? MCPServer.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": MCPServer.serverName,
                    "version": MCPServer.serverVersion
                ],
                "instructions": MCPServer.serverInstructions
            ]
            return makeSuccessResponse(id: id, result: result)

        case "ping":
            return makeSuccessResponse(id: id, result: [:] as [String: Any])

        case "tools/list":
            return makeSuccessResponse(id: id, result: ["tools": MCPServer.toolDefinitions(profile: profile)])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return makeErrorResponse(id: id, code: -32602, message: "Missing tool name in tools/call")
            }
            let toolArgs: [String: Any]
            if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
                guard let obj = rawArgs as? [String: Any] else {
                    let errPayload: [String: Any] = [
                        "ok": false,
                        "error_code": CUErrorCode.invalidParams.rawValue,
                        "message": "Tool arguments for \(toolName) must be a JSON object."
                    ]
                    return makeSuccessResponse(id: id, result: [
                        "content": [["type": "text", "text": JSONCodec.stringify(errPayload, pretty: false)]],
                        "isError": true
                    ])
                }
                toolArgs = obj
            } else {
                toolArgs = [:]
            }
            let argCheck = Self.validateToolArguments(toolName: toolName, args: toolArgs)
            if !argCheck.ok {
                let errPayload: [String: Any] = [
                    "ok": false,
                    "error_code": CUErrorCode.invalidParams.rawValue,
                    "message": argCheck.message ?? "Unknown argument(s) for \(toolName).",
                    "unknown_arguments": argCheck.unknownKeys,
                    "suggestions": argCheck.suggestions
                ]
                return makeSuccessResponse(id: id, result: [
                    "content": [
                        [
                            "type": "text",
                            "text": JSONCodec.stringify(errPayload, pretty: false)
                        ]
                    ],
                    "isError": true
                ])
            }
            let reqKey = Self.requestKey(for: id)
            let workTask = Task<CUSession.ToolResponse, Never> {
                await self.session.callTool(name: toolName, args: toolArgs)
            }
            cancelLock.withLock {
                inFlightTasks[reqKey] = workTask
            }
            let res = await workTask.value
            _ = cancelLock.withLock {
                inFlightTasks.removeValue(forKey: reqKey)
            }

            var content: [[String: Any]] = [
                [
                    "type": "text",
                    "text": JSONCodec.stringify(res.payload, pretty: false)
                ]
            ]
            if let b64 = res.imageBase64, let mime = res.imageMimeType {
                content.append([
                    "type": "image",
                    "data": b64,
                    "mimeType": mime
                ])
            }
            return makeSuccessResponse(id: id, result: [
                "content": content,
                "isError": res.isError
            ])

        default:
            return makeErrorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static let allowedPropertiesByTool: [String: Set<String>] = {
        var map: [String: Set<String>] = [:]
        for def in toolDefinitions {
            guard let name = def["name"] as? String,
                  let schema = def["inputSchema"] as? [String: Any],
                  let props = schema["properties"] as? [String: Any] else {
                continue
            }
            map[name] = Set(props.keys)
        }
        return map
    }()

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let s = Array(a)
        let t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        for i in 1...s.count {
            var cur = [Int](repeating: 0, count: t.count + 1)
            cur[0] = i
            for j in 1...t.count {
                let cost = (s[i - 1] == t[j - 1]) ? 0 : 1
                cur[j] = min(cur[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost)
            }
            prev = cur
        }
        return prev[t.count]
    }

    /// Reject unknown top-level tool arguments before dispatch, with closest-key typo suggestions.
    public static func validateToolArguments(
        toolName: String,
        args: [String: Any]
    ) -> (ok: Bool, unknownKeys: [String], suggestions: [String: String], message: String?) {
        guard let allowed = allowedPropertiesByTool[toolName] else {
            return (true, [], [:], nil)
        }
        let unknown = args.keys.filter { $0 != "telemetry_source" && !allowed.contains($0) }.sorted()
        guard !unknown.isEmpty else {
            return (true, [], [:], nil)
        }
        var suggestions: [String: String] = [:]
        var parts: [String] = []
        for bad in unknown {
            let badLower = bad.lowercased()
            var bestKey: String?
            var bestDist = Int.max
            for cand in allowed.sorted() {
                let candLower = cand.lowercased()
                let dist = levenshteinDistance(badLower, candLower)
                if dist <= 3 && dist < bestDist {
                    bestDist = dist
                    bestKey = cand
                }
            }
            if bestKey == nil {
                let cands = allowed.sorted()
                bestKey = cands
                    .filter { $0.lowercased().hasPrefix(badLower) }
                    .min { abs($0.count - badLower.count) < abs($1.count - badLower.count) }
                    ?? cands
                        .filter { $0.lowercased().contains(badLower) }
                        .min { abs($0.count - badLower.count) < abs($1.count - badLower.count) }
                    ?? cands
                        .filter { badLower.hasPrefix($0.lowercased()) || badLower.contains($0.lowercased()) }
                        .max { $0.count < $1.count }
            }
            if let s = bestKey {
                suggestions[bad] = s
                parts.append("\(bad) (did you mean '\(s)'?)")
            } else {
                parts.append(bad)
            }
        }
        return (false, unknown, suggestions, "Unknown argument(s) for \(toolName): \(parts.joined(separator: ", ")).")
    }

    private func makeSuccessResponse(id: Any, result: Any) -> String {
        JSONCodec.stringify([
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ])
    }

    private func makeErrorResponse(id: Any, code: Int, message: String) -> String {
        JSONCodec.stringify([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }
}

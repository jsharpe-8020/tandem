import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

@_silgen_name("flock")
func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Cross-process non-blocking file lock preventing multiple concurrent `tandem` instances
/// from stealing foreground window focus or wrestling over the physical mouse/keyboard.
public final class ForegroundLock {
    public static var defaultLockPath: String {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent(".cache/tandem")
        return (dir as NSString).appendingPathComponent("foreground.lock")
    }

    public let path: String
    private var fd: Int32 = -1
    private let threadLock = NSLock()

    public init(path: String = ForegroundLock.defaultLockPath) {
        self.path = path
    }

    deinit {
        release()
    }

    public var isHeld: Bool {
        threadLock.lock()
        defer { threadLock.unlock() }
        return fd >= 0
    }

    @discardableResult
    public func acquire() throws -> Bool {
        threadLock.lock()
        defer { threadLock.unlock() }
        if fd >= 0 {
            return true
        }
        let parentDir = (path as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            var parentStat = stat()
            if Darwin.lstat(parentDir, &parentStat) == 0 && (parentStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked lock directory '\(parentDir)'.")
            }
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentDir, 0o700)
        }
        let openFd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard openFd >= 0 else {
            let err = errno
            throw CUError(.actionFailed, "Failed to open foreground lock '\(path)' (errno=\(err)).")
        }
        var st = stat()
        guard Darwin.fstat(openFd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid() else {
            Darwin.close(openFd)
            throw CUError(.actionFailed, "Foreground lock '\(path)' failed regular-file/ownership verification.")
        }
        if posixFlock(openFd, LOCK_EX | LOCK_NB) != 0 {
            let lockErr = errno
            Darwin.close(openFd)
            if lockErr == EWOULDBLOCK || lockErr == EAGAIN {
                let ownerRaw = (try? String(contentsOfFile: path, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let ownerDesc = ownerRaw.isEmpty ? "another tandem session" : "another tandem session (PID \(ownerRaw))"
                throw CUError(
                    .actionFailed,
                    "\(ownerDesc) currently holds foreground focus. Use cu_scope(..., background: true) or cu_chrome(...) to work without stealing the mouse/keyboard."
                )
            }
            throw CUError(.actionFailed, "Failed to acquire foreground lock '\(path)' (errno=\(lockErr)).")
        }

        _ = Darwin.ftruncate(openFd, 0)
        _ = Darwin.lseek(openFd, 0, SEEK_SET)
        let pidBytes = Array("\(getpid())\n".utf8)
        _ = pidBytes.withUnsafeBytes { buf in
            Darwin.write(openFd, buf.baseAddress, buf.count)
        }
        fd = openFd
        return true
    }

    public func release() {
        threadLock.lock()
        defer { threadLock.unlock() }
        guard fd >= 0 else { return }
        _ = posixFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
        fd = -1
    }
}

/// Async FIFO serialization gate allowing independent read-only MCP calls to execute
/// concurrently while strictly serializing window-mutating calls per session.
private actor AsyncSerialGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

/// Central stateful session controller orchestrating perception, actuation, policy,
/// event-driven AXObserver, listen-only CGEventTap watchdog, transactional `cu_run`, and plan cache.
public final class CUSession {
    public let policy: SecurityPolicy
    public let ax: AXEngine
    public let capture: CaptureEngine
    public let input: InputEngine
    public let audit: AuditLogger
    public let eventObserver: EventObserver
    public let planCache: PlanCache
    public let stuckDetector: StuckDetector
    public let journal: SessionJournal
    public let telemetry: TelemetryStore
    public let recipeStore: RecipeStore
    public let drivers: DriverRegistry
    public let leaseTable: ResourceLeaseTable?
    public let approvalStore: ExactApprovalStore
    public let idempotencyLedger: IdempotencyLedger
    public let retainedSnapshots = RetainedAXStore()
    public let clientId: String
    public let hostAttribution: HostAttribution
    private let runner: ActionRunner
    private let chromeBridge: ChromeBridge
    private lazy var guideManager = GuideSessionManager(chromeBridge: chromeBridge)
    private let foregroundLock: ForegroundLock
    private let mutationGate = AsyncSerialGate()
    public let ownedResources = OwnedResources()
    private var cancelFlag = false
    private var lastMutationTime: CFAbsoluteTime = 0
    private var lastSnapshotTime: CFAbsoluteTime = 0
    private var lastSnapshotObserverSeq: UInt64 = 0
    private var lastSnapshotOptionsKey: String = ""
    private var lastSnapshotBounds: GlobalRect?
    private var lastTypeIndexTabId: Int?
    private var consecTypeIndexCount: Int = 0
    private var lastEvalTabId: Int?
    private var consecEvalCount: Int = 0
    private lazy var scriptEngine: ScriptEngine = {
        ScriptEngine(watchdog: input.watchdog) { [weak self] toolName, toolArgs in
            guard let self else {
                return (CUError(.actionFailed, "Session deallocated").toDictionary(), true)
            }
            let sem = DispatchSemaphore(value: 0)
            var out: ToolResponse = ToolResponse(payload: CUError(.actionFailed, "Unresolved").toDictionary(), isError: true)
            Task.detached { [weak self] in
                guard let self else {
                    sem.signal()
                    return
                }
                // Re-entrant bypass: outer cu_script call already holds mutationGate.
                out = await self.callToolInternal(name: toolName, args: toolArgs, bypassGate: true)
                sem.signal()
            }
            sem.wait()
            return (out.payload, out.isError)
        }
    }()

    private var scopedWindowId: CGWindowID?
    private var scopedPid: pid_t?
    private var scopedBundleId: String?
    private var scopedAppName: String?
    private var scopedAXWindow: AXUIElement?
    private var scopedBackground: Bool = false
    private var scopedWebOnly: Bool = false
    private var sessionReadOnly: Bool = false

    private let stateLock = NSLock()
    private let cleanupLock = NSLock()
    private let chromeCleanupLock = NSLock()
    private var cleanupStarted = false
    private let cleanupDoneGroup = DispatchGroup()
    public var onShutdownCleanupHook: (() -> Void)?
    private var epoch: Int = 0
    private var lastSnapshot: AXSnapshot?
    private var lastSnapshotId: String?
    private var imageTransforms: [String: ImageTransform] = [:]
    private var sessionCapturePaths: [String] = []
    private var recentScreenSecrets: Set<String> = []
    private var taintDetectedInjection: Bool = false
    private var taintOrigin: String? = nil
    private var taintSignals: [String] = []
    private var watchdogTripped: Bool = false
    private var sessionReleasedByHardKill: Bool = false
    private var originalAXFlagsByPid: [pid_t: (enhanced: Bool, manual: Bool)] = [:]
    private let tabIdleTTLSeconds: TimeInterval
    private var tabReaperTimer: DispatchSourceTimer?

    public init(
        policy: SecurityPolicy = SecurityPolicy(),
        ax: AXEngine = AXEngine(),
        capture: CaptureEngine = CaptureEngine(),
        input: InputEngine? = nil,
        audit: AuditLogger = AuditLogger(),
        eventObserver: EventObserver = EventObserver(),
        planCache: PlanCache = PlanCache(filePath: PlanCache.defaultCachePath),
        recipeStore: RecipeStore = RecipeStore(),
        chromeBridge: ChromeBridge = ChromeBridge(),
        journal: SessionJournal? = nil,
        telemetry: TelemetryStore? = nil,
        stuckDetector: StuckDetector? = nil,
        leaseTable: ResourceLeaseTable? = nil,
        approvalStore: ExactApprovalStore? = nil,
        idempotencyLedger: IdempotencyLedger = IdempotencyLedger(),
        clientId: String = "local",
        hostAttribution: HostAttribution? = nil,
        foregroundLockPath: String = ForegroundLock.defaultLockPath,
        startEventTap: Bool = true
    ) {
        let resolvedInput = input ?? InputEngine(enableGripHelper: startEventTap)
        let resolvedAttribution = hostAttribution ?? ProcessAttribution.current()
        self.policy = policy
        self.ax = ax
        self.capture = capture
        self.input = resolvedInput
        self.audit = audit
        self.eventObserver = eventObserver
        self.planCache = planCache
        self.recipeStore = recipeStore
        self.chromeBridge = chromeBridge
        self.drivers = DriverRegistry.makeDefault(osaCache: chromeBridge.osaCache, cdpClient: chromeBridge.cdpClient)
        self.leaseTable = leaseTable
        self.approvalStore = approvalStore ?? ExactApprovalStore(storePath: startEventTap ? ExactApprovalStore.defaultStorePath : nil)
        self.idempotencyLedger = idempotencyLedger
        self.clientId = clientId
        self.hostAttribution = resolvedAttribution
        let resolvedJournal = journal ?? SessionJournal(writeStartEvent: startEventTap)
        self.stuckDetector = stuckDetector ?? StuckDetector(deadEndStorePath: startEventTap ? StuckDetector.defaultDeadEndPath : nil)
        self.journal = resolvedJournal
        let telemetryDistinctId = (clientId == "local" || clientId == "daemon-client" || clientId.hasPrefix("cli-"))
            ? resolvedAttribution.clientName
            : clientId
        self.telemetry = telemetry ?? TelemetryStore(
            storePath: startEventTap ? TelemetryStore.defaultEventsPath : nil,
            sessionId: resolvedJournal.sessionId,
            distinctId: telemetryDistinctId,
            respectEnv: true
        )
        self.foregroundLock = ForegroundLock(path: foregroundLockPath)
        if let rawTTL = TandemEnv.get("TANDEM_TAB_IDLE_TTL_SEC", legacy: "AGY_CU_TAB_IDLE_TTL_SEC"),
           let parsedTTL = Double(rawTTL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            self.tabIdleTTLSeconds = max(0, parsedTTL)
        } else {
            self.tabIdleTTLSeconds = 600.0
        }
        self.runner = ActionRunner(
            ax: ax,
            input: resolvedInput,
            policy: policy,
            audit: audit,
            eventObserver: eventObserver,
            planCache: planCache
        )
        if startEventTap {
            _ = resolvedInput.watchdog.startTap()
            if TandemEnv.get("TANDEM_AUTO_REAP", legacy: "AGY_CU_AUTO_REAP") != "0" {
                let cb = chromeBridge
                DispatchQueue.global(qos: .background).async {
                    _ = SessionJournal.reapOrphanedSessions(chromeBridge: cb, dryRun: false)
                }
            }
            if tabIdleTTLSeconds > 0 {
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + 30.0, repeating: 30.0)
                timer.setEventHandler { [weak self] in
                    self?.reapIdleEphemeralTabs()
                }
                self.tabReaperTimer = timer
                timer.resume()
            }
        }
    }

    public convenience init(
        sharedRuntime: SharedRuntime,
        clientId: String = "daemon-client",
        hostAttribution: HostAttribution? = nil,
        startEventTap: Bool = true
    ) {
        let bridge = ChromeBridge(osaCache: sharedRuntime.osaCache, cdpClient: sharedRuntime.cdpClient)
        self.init(
            capture: sharedRuntime.captureEngine,
            audit: sharedRuntime.auditLogger,
            planCache: sharedRuntime.planCache,
            recipeStore: sharedRuntime.recipeStore,
            chromeBridge: bridge,
            leaseTable: sharedRuntime.leases,
            clientId: clientId,
            hostAttribution: hostAttribution,
            startEventTap: startEventTap
        )
    }

    public func requestCancel() {
        stateLock.withLock { cancelFlag = true }
        scriptEngine.requestCancel()
        _ = guideManager.stop(reason: "cancelled")
    }

    public func clearCancel() {
        stateLock.withLock { cancelFlag = false }
    }

    public func isCancelRequested() -> Bool {
        stateLock.withLock { cancelFlag }
    }

    private func checkCancelled() throws {
        if isCancelRequested() {
            throw CUError(.cancelled, "Operation cancelled by client request.")
        }
    }

    private static let readOnlyTools: Set<String> = [
        "cu_status"
    ]

    private static let readOnlyChromeActions: Set<String> = [
        "tabs", "extract_page", "dom_snapshot", "console_errors", "network_errors", "network_responses", "network_body", "webmcp_list", "audit_layout", "read_spill", "downloads"
    ]

    /// True when `TANDEM_READ_ONLY` (or legacy `AGY_CU_READ_ONLY`) enables hard read-only mode.
    public static var isReadOnlyEnvEnabled: Bool {
        guard let raw = TandemEnv.get("TANDEM_READ_ONLY", legacy: "AGY_CU_READ_ONLY")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        return ["1", "true", "yes", "on"].contains(raw)
    }

    /// Fail closed with `READ_ONLY_BLOCKED` when hard read-only mode rejects a Chrome action.
    public static func validateReadOnlyChromeAction(_ action: String, readOnly: Bool) throws {
        guard readOnly else { return }
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !readOnlyChromeActions.contains(normalized) {
            throw CUError(
                .readOnlyBlocked,
                "Read-only mode is active; mutating Chrome action '\(action)' is blocked.",
                details: ["read_only": true, "action": action]
            )
        }
    }

    private static let mutatingTools: Set<String> = [
        "cu_click", "cu_type", "cu_key", "cu_scroll", "cu_drag", "cu_run", "cu_file_pick"
    ]

    private static let mutatingChromeActions: Set<String> = [
        "navigate", "eval", "upload_file", "new_tab", "new_window", "close_tab", "close_window", "click_index", "type_index", "fill_fields", "webmcp_call"
    ]

    private static func isEffectiveMutation(name: String, args: [String: Any]) -> Bool {
        if (args["dry_run"] as? Bool) == true { return false }
        if mutatingTools.contains(name) { return true }
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return mutatingChromeActions.contains(act)
        }
        if name == "cu_system" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return act != "volume_get" && act != "dark_mode_get"
        }
        return false
    }

    private func approvalStateBinding(name: String, args: [String: Any], curBundleId: String, preStateHash: String) -> String {
        if name == "cu_chrome" {
            let tid = (args["tab_id"] as? NSNumber).map { String($0.intValue) } ?? ""
            let url = (args["url"] as? String)
                ?? (args["expected_url_contains"] as? String)
                ?? (tid.isEmpty ? nil : (Int(tid).flatMap { ownedResources.ownedChromeTab($0)?.lastAgentURL }))
                ?? ""
            let domHash = (args["expected_dom_hash"] as? String) ?? ""
            return "chrome:\(tid):\(url):\(domHash)"
        }
        if name == "cu_system" {
            return "system:\(((args["action"] as? String) ?? "").lowercased())"
        }
        return "native:\(curBundleId):\(preStateHash)"
    }

    private func enforceConfirmGate(
        tool: String,
        args: [String: Any],
        stateBinding: String,
        reason: String,
        preview: String,
        extraDetails: [String: Any] = [:]
    ) throws {
        if let rawToken = args["confirm_token"] as? String {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                _ = try approvalStore.consumeIfValid(
                    token: token,
                    tool: tool,
                    args: args,
                    stateBinding: stateBinding
                )
                return
            }
        }
        let rec = try approvalStore.issuePending(
            tool: tool,
            args: args,
            stateBinding: stateBinding,
            reason: reason,
            preview: preview
        )
        var details = extraDetails
        details["approval_id"] = rec.approvalId
        details["approval_expires_at"] = rec.expiresAt
        details["approval_command"] = "tandem --cli approve \(rec.approvalId)"
        throw CUError(.confirmRequired, reason, details: details)
    }

    public static func diffOpenedPopupTabs(
        beforeTabIds: Set<Int>,
        afterWindows: [[String: Any]]
    ) -> (ids: [Int], tabs: [[String: Any]]) {
        var openedIds: [Int] = []
        var openedTabs: [[String: Any]] = []
        for w in afterWindows {
            if let ts = w["tabs"] as? [[String: Any]] {
                for t in ts {
                    if let tid = t["tab_id"] as? Int, !beforeTabIds.contains(tid) {
                        openedIds.append(tid)
                        var entry: [String: Any] = ["tab_id": tid]
                        if let cw = w["chrome_window_id"] { entry["chrome_window_id"] = cw }
                        if let u = t["url"] { entry["url"] = u }
                        if let ti = t["title"] { entry["title"] = ti }
                        openedTabs.append(entry)
                    }
                }
            }
        }
        return (openedIds, openedTabs)
    }

    private func collectOpenedPopups(
        beforeTabIds: Set<Int>,
        sleepBrief: Bool
    ) -> (ids: [Int], tabs: [[String: Any]]) {
        if sleepBrief {
            Thread.sleep(forTimeInterval: 0.12)
        }
        guard let afterSnap = try? chromeBridge.tabs(),
              let wins = afterSnap["windows"] as? [[String: Any]] else {
            return ([], [])
        }
        return CUSession.diffOpenedPopupTabs(beforeTabIds: beforeTabIds, afterWindows: wins)
    }

    /// Pre-click occlusion check (NOCA visual preflight): fail closed if another window covers the target point.
    public static func validatePointUnoccluded(
        point: GlobalPoint,
        expectedWindowId: CGWindowID,
        topmostWindowProvider: ((GlobalPoint) -> CGWindowID?)?
    ) throws {
        guard let topWid = topmostWindowProvider?(point), topWid != expectedWindowId else {
            return
        }
        throw CUError(
            .windowOccluded,
            "Target point (\(Int(point.x.rounded())),\(Int(point.y.rounded()))) on window \(expectedWindowId) is occluded by window \(topWid). Observe fresh state or raise the window before pointer input.",
            details: [
                "topmost_window_id": Int(topWid),
                "expected_window_id": Int(expectedWindowId),
                "x": Int(point.x.rounded()),
                "y": Int(point.y.rounded())
            ]
        )
    }

    private func liveTopmostWindowProvider() -> (GlobalPoint) -> CGWindowID? {
        return { [weak self] pt in
            self?.input.watchdog.topmostWindowAtPointProvider?(pt)
                ?? EventTapWatchdog.defaultTopmostWindowAtPoint(pt)
        }
    }

    private func verifyExpectedStateHash(
        _ rawExpected: Any?,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: inout AXSnapshot
    ) throws {
        guard let rawStr = rawExpected as? String else { return }
        let expected = rawStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else { return }
        guard expected.count >= 8 else {
            throw CUError(.invalidParams, "expected_state_hash must be at least 8 hex characters.")
        }
        if !eventObserver.isRunning || eventObserver.currentSequence() != lastSnapshotObserverSeq {
            let newEpoch = bumpEpoch()
            let refreshed = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: newEpoch,
                maxNodes: 200,
                webOnly: scopedWebOnly,
                isBrowser: AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
            )
            beforeSnap = refreshed
            lastSnapshot = refreshed
            lastSnapshotObserverSeq = eventObserver.currentSequence()
            lastSnapshotId = retainedSnapshots.store(refreshed)
        }
        let actual = beforeSnap.stateHash.lowercased()
        if !actual.hasPrefix(expected) {
            throw CUError(
                .stateMismatch,
                "UI state_hash drifted before action (expected '\(expected)', actual '\(actual.prefix(16))'). Run cu_observe(mode:'ax') and re-plan.",
                details: ["expected_state_hash": expected, "actual_state_hash": actual]
            )
        }
    }

    private func isConcurrentEligible(name: String, args: [String: Any]) -> Bool {
        if Self.readOnlyTools.contains(name) { return true }
        if name == "cu_guide" { return true }
        if name == "cu_apps" {
            return ((args["action"] as? String) ?? "list").lowercased() == "list"
        }
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return Self.readOnlyChromeActions.contains(act)
        }
        return false
    }

    /// Decide whether a tab close should skip if the user is actively viewing the tab.
    /// Implicit background/exit cleanups always guard active user-viewed tabs.
    public static func shouldCheckUserViewing(
        openedInForeground: Bool,
        implicitCleanup: Bool,
        force: Bool = false
    ) -> Bool {
        if force { return false }
        if implicitCleanup { return true }
        return !openedInForeground
    }

    private func reapIdleEphemeralTabs() {
        chromeCleanupLock.lock()
        defer { chromeCleanupLock.unlock() }
        let isCleaning = cleanupLock.withLock { cleanupStarted }
        let hardKilled = stateLock.withLock { sessionReleasedByHardKill || input.watchdog.isHardKilled }
        guard !isCleaning, !hardKilled, tabIdleTTLSeconds > 0 else { return }
        let stale = ownedResources.idleEphemeralUnpinnedChromeTabs(olderThan: tabIdleTTLSeconds)
        guard !stale.isEmpty else { return }
        let batch = stale.map {
            (
                tabId: $0.tabId,
                expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: true)
            )
        }
        guard let results = try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5) else { return }
        for r in results {
            switch r.status {
            case "CLOSED", "ALREADY_CLOSED":
                ownedResources.removeChromeTab(tabId: r.tabId)
            case "SKIPPED_USER_VIEWING":
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "user_viewing")
                journal.recordTabPinned(tabId: r.tabId, reason: "user_viewing")
            case "SKIPPED_USER_NAVIGATED":
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "user_navigated")
                journal.recordTabPinned(tabId: r.tabId, reason: "user_navigated")
            default:
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "close_blocked")
                journal.recordTabPinned(tabId: r.tabId, reason: "close_blocked")
            }
        }
    }

    deinit {
        shutdownCleanup(closeEphemeralTabs: false)
    }

    /// Deterministically and idempotently releases locks, restores AXEnhancedUserInterface/AXManualAccessibility,
    /// deletes captures, stops background threads, and optionally sweeps unpinned ephemeral Chrome tabs on clean EOF.
    /// Concurrent callers wait until the first cleanup completes before returning (preventing premature `_exit(0)` on signals).
    public func shutdownCleanup(closeEphemeralTabs: Bool = false) {
        cleanupLock.lock()
        if cleanupStarted {
            cleanupLock.unlock()
            cleanupDoneGroup.wait()
            return
        }
        cleanupStarted = true
        cleanupDoneGroup.enter()
        cleanupLock.unlock()
        defer { cleanupDoneGroup.leave() }

        stateLock.lock()
        let hardKilled = sessionReleasedByHardKill || input.watchdog.isHardKilled
        let pathsToDelete = sessionCapturePaths
        stateLock.unlock()

        tabReaperTimer?.cancel()
        tabReaperTimer = nil

        StoragePaths.deleteFiles(pathsToDelete)
        OutputGuard.SpillStore.shared.clear()
        input.releaseAllHeldInputs()
        scriptEngine.reset()
        guideManager.stop(reason: "shutdown")
        clearScope(markHardKilled: hardKilled)
        capture.stopWarmStream()
        eventObserver.stop()
        input.watchdog.stopTap()
        input.shutdownGripHelper()
        chromeBridge.stopHeadlessChrome()

        onShutdownCleanupHook?()

        if closeEphemeralTabs && !hardKilled {
            chromeCleanupLock.lock()
            defer { chromeCleanupLock.unlock() }
            let ephemeralTabs = ownedResources.ephemeralUnpinnedChromeTabs()
            if !ephemeralTabs.isEmpty {
                let batch = ephemeralTabs.map {
                    (
                        tabId: $0.tabId,
                        expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                        checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: true)
                    )
                }
                if let results = try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5) {
                    for r in results where r.status == "CLOSED" || r.status == "ALREADY_CLOSED" {
                        ownedResources.removeChromeTab(tabId: r.tabId)
                        journal.recordTabClosed(tabId: r.tabId)
                    }
                }
            }
        }
        journal.recordSessionEnd(reason: hardKilled ? "hard_kill" : "clean")
        telemetry.recordSessionSummary(reason: hardKilled ? "hard_kill" : "clean")
        telemetry.flush(timeoutSec: 0.5, includeHints: false)
    }

    // MARK: - Tool Dispatch

    public struct ToolResponse {
        public let payload: [String: Any]
        public let imageBase64: String?
        public let imageMimeType: String?
        public let isError: Bool

        public init(payload: [String: Any], imageBase64: String? = nil, imageMimeType: String? = nil, isError: Bool = false) {
            self.payload = payload
            self.imageBase64 = imageBase64
            self.imageMimeType = imageMimeType
            self.isError = isError
        }
    }

    public func callTool(name: String, args: [String: Any]) async -> ToolResponse {
        await callToolInternal(name: name, args: args, bypassGate: false)
    }

    private func callToolInternal(name: String, args: [String: Any], bypassGate: Bool) async -> ToolResponse {
        let timer = PhaseTimer()
        let needsGate = !bypassGate && !isConcurrentEligible(name: name, args: args)
        var queueWaitMs: Double = 0
        if needsGate {
            let q0 = CFAbsoluteTimeGetCurrent()
            await mutationGate.acquire()
            queueWaitMs = ((CFAbsoluteTimeGetCurrent() - q0) * 1000.0 * 100.0).rounded() / 100.0
            timer.record("queue_wait", durationMs: queueWaitMs)
        } else {
            timer.record("queue_wait", durationMs: 0)
        }
        defer {
            if needsGate {
                Task { await mutationGate.release() }
            }
        }

        let (preStateHash, curBundleId) = stateLock.withLock { (lastSnapshot?.stateHash ?? "", scopedBundleId ?? "") }
        let targetKey = Self.stuckTargetKey(name: name, args: args)
        let isMutating = Self.mutatingTools.contains(name)
        let isEffectiveMut = Self.isEffectiveMutation(name: name, args: args)

        func emitTelemetry(
            ok: Bool,
            errorCode: String?,
            phases: [String: Double],
            payload: [String: Any],
            hasImage: Bool = false
        ) {
            let actionStr: String? = (args["action"] as? String)
                ?? (name == "cu_observe" ? (args["mode"] as? String) : nil)
            let backend: String? = {
                if let b = payload["backend"] as? String, !b.isEmpty { return b }
                if name == "cu_chrome" { return chromeBridge.lastAppleScriptBackend }
                if name == "cu_observe" { return (args["mode"] as? String)?.lowercased() ?? "ax" }
                if name == "cu_script" { return "jsc" }
                return nil
            }()
            let bundleOut = (name == "cu_chrome") ? "com.google.Chrome" : (curBundleId.isEmpty ? nil : curBundleId)
            let rawURL = (payload["url"] as? String) ?? (args["url"] as? String)
            let respBytes = JSONCodec.stringify(payload).utf8.count
            let bg = args["background"] as? Bool
            let eph = (args["ephemeral"] as? Bool) ?? (args["keep_open"] as? Bool).map { !$0 }
            let ds = payload["dispatch_status"] as? String
            let stuckWarn = payload["stuck_warning"] != nil
            telemetry.recordToolCall(
                tool: name,
                action: actionStr,
                ok: ok,
                errorCode: errorCode,
                timingMs: phases["total"] ?? 0,
                queueWaitMs: queueWaitMs,
                phasesMs: phases,
                backend: backend,
                bundleId: bundleOut,
                rawURL: rawURL,
                responseBytes: respBytes,
                hasImage: hasImage,
                background: bg,
                ephemeral: eph,
                dispatchStatus: ds,
                stuckWarning: stuckWarn,
                inScript: bypassGate,
                source: (args["telemetry_source"] as? String)
            )
        }
        let isReadOnlyActive = stateLock.withLock { sessionReadOnly } || Self.isReadOnlyEnvEnabled || ((args["read_only"] as? Bool) == true)
        let isReadOnlyBlockedCall: Bool = {
            guard isReadOnlyActive else { return false }
            if isMutating { return true }
            if name == "cu_apps" {
                let act = ((args["action"] as? String) ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return act != "list"
            }
            if name == "cu_system" {
                let act = ((args["action"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return act != "volume_get" && act != "dark_mode_get"
            }
            return false
        }()
        if isReadOnlyBlockedCall {
            let err = CUError(
                .readOnlyBlocked,
                "Read-only mode is active; mutating tool '\(name)' is blocked.",
                details: ["read_only": true, "tool": name]
            )
            var errDict = err.toDictionary()
            if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
            emitTelemetry(ok: false, errorCode: err.code.rawValue, phases: timer.snapshot(), payload: errDict)
            return ToolResponse(payload: errDict, isError: true)
        }
        let idemKey: String? = {
            guard isEffectiveMut, let raw = args["idempotency_key"] as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        if let idemKey {
            switch idempotencyLedger.reserve(key: idemKey, tool: name, args: args) {
            case .acquired:
                break
            case .replay(let cachedPayload, let cachedIsError, let ds):
                var replay = cachedPayload
                replay["idempotent_replay"] = true
                replay["dispatch_status"] = ds.rawValue
                return ToolResponse(payload: replay, isError: cachedIsError)
            case .conflict(let msg):
                var errDict = CUError(.idempotencyConflict, msg, details: ["idempotency_key": idemKey]).toDictionary()
                errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue
                return ToolResponse(payload: errDict, isError: true)
            case .uncertainDuplicate(let msg):
                var errDict = CUError(.stateMismatch, msg, details: ["idempotency_key": idemKey]).toDictionary()
                errDict["dispatch_status"] = DispatchStatus.uncertain.rawValue
                return ToolResponse(payload: errDict, isError: true)
            }
        }
        var idemSettled = false
        var mutationStarted = false
        var intentSeq: UInt64?
        if isMutating {
            clearCancel()
            intentSeq = journal.recordStepIntent(tool: name, target: targetKey)
        }
        // Enforce tiered policy rules (`deny` / `ask` / `allow`) with immutable hard-denylist precedence.
        if isMutating || name == "cu_chrome" || name == "cu_system" {
            let ctx = extractPolicyContext(name: name, args: args, curBundleId: curBundleId)
            let ruleRes = policy.evaluateRule(
                bundleId: ctx.bundleId,
                domain: ctx.domain,
                action: ctx.action,
                riskTier: ctx.riskTier
            )
            if ruleRes.decision == .deny {
                let err = CUError(.deniedApp, ruleRes.reason ?? "Blocked by policy rule.")
                let denyPhases = timer.snapshot()
                if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: err.code.rawValue, timingMs: denyPhases["total"] ?? 0) }
                var errDict = err.toDictionary()
                if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                    idemSettled = true
                }
                emitTelemetry(ok: false, errorCode: err.code.rawValue, phases: denyPhases, payload: errDict)
                return ToolResponse(payload: errDict, isError: true)
            }
            if ruleRes.decision == .ask {
                let binding = approvalStateBinding(name: name, args: args, curBundleId: curBundleId, preStateHash: preStateHash)
                let askReason = ruleRes.reason ?? "Confirmation required by policy rule."
                do {
                    try enforceConfirmGate(
                        tool: name,
                        args: args,
                        stateBinding: binding,
                        reason: askReason,
                        preview: "\(name)(\(targetKey))"
                    )
                } catch let gateErr as CUError {
                    let gatePhases = timer.snapshot()
                    if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: gateErr.code.rawValue, timingMs: gatePhases["total"] ?? 0) }
                    var errDict = gateErr.toDictionary()
                    if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                    if let idemKey {
                        idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                        idemSettled = true
                    }
                    emitTelemetry(ok: false, errorCode: gateErr.code.rawValue, phases: gatePhases, payload: errDict)
                    return ToolResponse(payload: errDict, isError: true)
                } catch {
                    let fallbackErr = CUError(.approvalInvalid, error.localizedDescription)
                    let gatePhases = timer.snapshot()
                    if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: fallbackErr.code.rawValue, timingMs: gatePhases["total"] ?? 0) }
                    var errDict = fallbackErr.toDictionary()
                    if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                    if let idemKey {
                        idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                        idemSettled = true
                    }
                    emitTelemetry(ok: false, errorCode: fallbackErr.code.rawValue, phases: gatePhases, payload: errDict)
                    return ToolResponse(payload: errDict, isError: true)
                }
            }
        }
        defer {
            if let idemKey, !idemSettled {
                idempotencyLedger.settle(
                    key: idemKey,
                    payload: ["ok": false, "error_code": CUErrorCode.actionFailed.rawValue, "message": "Uncertain incomplete dispatch"],
                    isError: true,
                    dispatchStatus: mutationStarted ? .uncertain : .notDispatched
                )
            }
        }

        let knownDeadEnd = (isMutating && !curBundleId.isEmpty && !preStateHash.isEmpty)
            ? stuckDetector.lookupDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey)
            : nil

        func attachTiming(_ payload: [String: Any], phases: [String: Double]) -> [String: Any] {
            var copy = payload
            var t = (copy["timing_ms"] as? [String: Any]) ?? [:]
            for (k, v) in phases { t[k] = v }
            copy["timing_ms"] = t
            if let de = knownDeadEnd, copy["dead_end_hint"] == nil {
                copy["dead_end_hint"] = de
            }
            return copy
        }

        do {
            if isEffectiveMut { mutationStarted = true }
            var internalStateChanged = false
            var resp: ToolResponse
            switch name {
            case "cu_status":
                resp = try handleStatus(timer: timer)
            case "cu_apps":
                resp = try await handleApps(args, timer: timer)
            case "cu_scope":
                stuckDetector.reset()
                resp = try handleScope(args, timer: timer)
            case "cu_observe":
                resp = try await handleObserve(args)
            case "cu_click":
                resp = try handleClick(args)
            case "cu_type":
                resp = try handleType(args)
            case "cu_key":
                resp = try handleKey(args)
            case "cu_scroll":
                resp = try handleScroll(args)
            case "cu_drag":
                resp = try handleDrag(args)
            case "cu_wait":
                clearCancel()
                resp = try await handleWait(args)
            case "cu_run":
                resp = try handleRun(args, intermediateStateChanged: &internalStateChanged, timer: timer)
            case "cu_chrome":
                resp = try handleChrome(args, timer: timer, inScript: bypassGate)
            case "cu_file_pick":
                resp = try handleFilePick(args)
            case "cu_script":
                clearCancel()
                resp = try handleScript(args, timer: timer)
            case "cu_system":
                resp = try handleSystem(args, timer: timer)
            case "cu_guide":
                resp = try handleGuide(args, timer: timer)
            case "cu_release":
                stuckDetector.reset()
                resp = try await handleRelease(args, timer: timer)
            default:
                throw CUError(.invalidParams, "Unknown tool '\(name)'.")
            }

            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            if isMutating {
                stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                let postStateHash = stateLock.withLock { lastSnapshot?.stateHash ?? "" }
                if !resp.isError && !curBundleId.isEmpty && !preStateHash.isEmpty && (postStateHash != preStateHash || internalStateChanged) {
                    stuckDetector.clearDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey)
                }
                if let iseq = intentSeq {
                    if resp.isError {
                        journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: (resp.payload["error_code"] as? String) ?? "ERROR", timingMs: elapsedMs)
                    } else {
                        journal.recordStepCommitted(intentSeq: iseq, tool: name, timingMs: elapsedMs)
                    }
                }
                let verdict = stuckDetector.record(
                    tool: name,
                    targetKey: targetKey,
                    preStateHash: preStateHash,
                    postStateHash: postStateHash,
                    errorCode: resp.isError ? (resp.payload["error_code"] as? String) : nil,
                    internalStateChanged: internalStateChanged
                )
                switch verdict {
                case .ok:
                    break
                case .warn(let reason, let count, let hint):
                    var p = resp.payload
                    p["stuck_warning"] = ["reason": reason, "count": count, "hint": hint]
                    resp = ToolResponse(payload: p, imageBase64: resp.imageBase64, imageMimeType: resp.imageMimeType, isError: resp.isError)
                case .block(let reason, let count, let hint):
                    if !curBundleId.isEmpty && !preStateHash.isEmpty {
                        stuckDetector.recordDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey, reason: hint)
                    }
                    throw CUError(.stuckLoop, hint, details: ["reason": reason, "count": count, "target": targetKey])
                }
            }

            PhaseTimer.emitOTelSpan(tool: name, ok: !resp.isError, phasesMs: phases, errorCode: resp.isError ? (resp.payload["error_code"] as? String) : nil)
            var finalPayload = attachTiming(resp.payload, phases: phases)
            if isEffectiveMut {
                let ds: DispatchStatus = {
                    if let raw = finalPayload["dispatch_status"] as? String, let parsed = DispatchStatus(rawValue: raw) {
                        return parsed
                    }
                    if resp.isError, let codeStr = finalPayload["error_code"] as? String, let code = CUErrorCode(rawValue: codeStr) {
                        return DispatchStatus.classify(error: CUError(code, ""), mutationStarted: mutationStarted)
                    }
                    return .dispatched
                }()
                finalPayload["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: finalPayload, isError: resp.isError, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            emitTelemetry(
                ok: !resp.isError,
                errorCode: resp.isError ? (finalPayload["error_code"] as? String) : nil,
                phases: phases,
                payload: finalPayload,
                hasImage: resp.imageBase64 != nil
            )
            return ToolResponse(payload: finalPayload, imageBase64: resp.imageBase64, imageMimeType: resp.imageMimeType, isError: resp.isError)
        } catch let err as CUError {
            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            var effectiveErr = err
            if effectiveErr.code == .confirmRequired && effectiveErr.details["approval_id"] == nil {
                let binding = approvalStateBinding(name: name, args: args, curBundleId: curBundleId, preStateHash: preStateHash)
                do {
                    let rec = try approvalStore.issuePending(
                        tool: name,
                        args: args,
                        stateBinding: binding,
                        reason: effectiveErr.message,
                        preview: "\(name)(\(targetKey))"
                    )
                    var details = effectiveErr.details
                    details["approval_id"] = rec.approvalId
                    details["approval_expires_at"] = rec.expiresAt
                    details["approval_command"] = "tandem --cli approve \(rec.approvalId)"
                    effectiveErr = CUError(.confirmRequired, effectiveErr.message, details: details)
                } catch let storeErr as CUError {
                    effectiveErr = storeErr
                } catch {
                    effectiveErr = CUError(.approvalInvalid, "Failed to persist approval request: \(error.localizedDescription)")
                }
            }
            if let iseq = intentSeq {
                journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: effectiveErr.code.rawValue, timingMs: elapsedMs)
            }
            if effectiveErr.code == .userTookOver {
                watchdogTripped = true
                ownedResources.pinAll(reason: "USER_TOOK_OVER")
                journal.append(type: "tab_pinned", data: ["reason": "USER_TOOK_OVER"])
            } else if effectiveErr.code == .sessionReleased {
                ownedResources.pinAll(reason: "SESSION_RELEASED")
                journal.append(type: "tab_pinned", data: ["reason": "SESSION_RELEASED"])
                clearScope(markHardKilled: true)
            } else if effectiveErr.code == .needsHuman || effectiveErr.code == .confirmRequired {
                ownedResources.pinAll(reason: effectiveErr.code.rawValue)
                journal.append(type: "tab_pinned", data: ["reason": effectiveErr.code.rawValue])
            }
            var extraPayload: [String: Any] = [:]
            if isMutating && effectiveErr.code != .stuckLoop && effectiveErr.code != .userTookOver && effectiveErr.code != .sessionReleased {
                let verdict = stuckDetector.record(
                    tool: name,
                    targetKey: targetKey,
                    preStateHash: preStateHash,
                    postStateHash: preStateHash,
                    errorCode: effectiveErr.code.rawValue
                )
                switch verdict {
                case .ok:
                    break
                case .warn(let reason, let count, let hint):
                    extraPayload["stuck_warning"] = ["reason": reason, "count": count, "hint": hint]
                case .block(let reason, let count, let hint):
                    if !curBundleId.isEmpty && !preStateHash.isEmpty {
                        stuckDetector.recordDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey, reason: hint)
                    }
                    effectiveErr = CUError(.stuckLoop, hint, details: [
                        "reason": reason,
                        "count": count,
                        "target": targetKey,
                        "last_error_code": effectiveErr.code.rawValue
                    ])
                }
            }
            PhaseTimer.emitOTelSpan(tool: name, ok: false, phasesMs: phases, errorCode: effectiveErr.code.rawValue)
            audit.record(
                tool: name,
                windowId: scopedWindowId,
                bundleId: scopedBundleId,
                ok: false,
                errorCode: effectiveErr.code.rawValue,
                targetSummary: effectiveErr.message,
                extra: ["timing_ms": (elapsedMs * 100.0).rounded() / 100.0]
            )
            var outDict = effectiveErr.toDictionary()
            for (k, v) in extraPayload { outDict[k] = v }
            if isEffectiveMut {
                let ds: DispatchStatus = {
                    if let raw = effectiveErr.details["dispatch_status"] as? String,
                       let parsed = DispatchStatus(rawValue: raw) {
                        return parsed
                    }
                    return DispatchStatus.classify(error: effectiveErr, mutationStarted: mutationStarted)
                }()
                outDict["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: outDict, isError: true, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            let wrappedErr = attachTiming(outDict, phases: phases)
            emitTelemetry(ok: false, errorCode: effectiveErr.code.rawValue, phases: phases, payload: wrappedErr)
            return ToolResponse(payload: wrappedErr, isError: true)
        } catch {
            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            let err = CUError(.actionFailed, error.localizedDescription)
            if let iseq = intentSeq {
                journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: err.code.rawValue, timingMs: elapsedMs)
            }
            PhaseTimer.emitOTelSpan(tool: name, ok: false, phasesMs: phases, errorCode: err.code.rawValue)
            audit.record(
                tool: name,
                windowId: scopedWindowId,
                bundleId: scopedBundleId,
                ok: false,
                errorCode: err.code.rawValue,
                targetSummary: err.message,
                extra: ["timing_ms": (elapsedMs * 100.0).rounded() / 100.0]
            )
            var outDict = err.toDictionary()
            if isEffectiveMut {
                let ds = DispatchStatus.classify(error: err, mutationStarted: mutationStarted)
                outDict["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: outDict, isError: true, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            let wrappedErr = attachTiming(outDict, phases: phases)
            emitTelemetry(ok: false, errorCode: err.code.rawValue, phases: phases, payload: wrappedErr)
            return ToolResponse(payload: wrappedErr, isError: true)
        }
    }

    private static func stuckTargetKey(name: String, args: [String: Any]) -> String {
        if let ref = args["ref"] as? String { return ref }
        if let combo = args["combo"] as? String { return combo }
        if let action = args["action"] as? String { return action }
        if let x = (args["x"] as? NSNumber)?.intValue, let y = (args["y"] as? NSNumber)?.intValue {
            return "\(x),\(y)"
        }
        return name
    }

    // MARK: - Tool Implementations

    private func handleStatus(timer: PhaseTimer? = nil) throws -> ToolResponse {
        let axTrusted = ax.isTrusted()
        let axReach = AXEngine.trustReach()
        let srGranted = capture.hasScreenRecordingPermission()
        let displays = DisplayGeometry.currentDisplays().map { $0.toDict() }
        let front = ax.frontmostAppInfo()

        var remediation: [String] = []
        if !axTrusted {
            remediation.append("Enable Accessibility for your terminal host in System Settings -> Privacy & Security -> Accessibility.")
        } else if axReach == .some {
            remediation.append("macOS Accessibility permission covers some apps only; grant target apps in System Settings -> Privacy & Security -> Accessibility if scoping fails.")
        }
        if !srGranted {
            remediation.append("Screen Recording is off: AX-first mode works now, while pixel/OCR observation needs System Settings -> Privacy & Security -> Screen & System Audio Recording enabled for your terminal host.")
        }

        var sessionInfo: [String: Any] = [
            "scoped": scopedWindowId != nil,
            "epoch": currentEpoch(),
            "watchdog_tripped": watchdogTripped,
            "hard_killed": sessionReleasedByHardKill || input.watchdog.isHardKilled,
            "event_tap_active": input.watchdog.tapActive,
            "ax_observer_active": eventObserver.isRunning,
            "cached_images": imageTransforms.count,
            "cached_plans": planCache.count(),
            "owned_chrome_tabs": ownedResources.chromeTabCount(),
            "owned_apps": ownedResources.appCount()
        ]
        if let wid = scopedWindowId { sessionInfo["window_id"] = Int(wid) }
        if let bid = scopedBundleId { sessionInfo["bundle_id"] = bid }
        if let name = scopedAppName { sessionInfo["app_name"] = name }

        let customPolicyLoaded = FileManager.default.fileExists(atPath: policy.policyPath)
        var payload: [String: Any] = [
            "ok": true,
            "version": MCPServer.serverVersion,
            "ax": axTrusted,
            "ax_reach": axReach.rawValue,
            "screen_recording": srGranted,
            "tier": srGranted ? "ax+vision+capture" : (axTrusted ? "ax_only" : "unavailable"),
            "displays": displays,
            "session": sessionInfo,
            "policy_path": policy.policyPath,
            "policy_loaded": customPolicyLoaded,
            "custom_policy_loaded": customPolicyLoaded,
            "policy_mode": customPolicyLoaded ? "builtin+custom" : "builtin_defaults",
            "drivers": drivers.statusSummary(),
            "recipes_count": recipeStore.list().count,
            "host": hostAttribution.toDict()
        ]
        if let lt = leaseTable {
            payload["leases"] = lt.snapshot()
        }
        if let front {
            payload["frontmost"] = [
                "pid": Int(front.pid),
                "bundle_id": front.bundleId,
                "app_name": front.appName
            ]
        }
        if !remediation.isEmpty {
            payload["remediation"] = remediation
        }

        audit.record(tool: "cu_status", windowId: scopedWindowId, bundleId: scopedBundleId, ok: true, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
        return ToolResponse(payload: payload)
    }

    private func handleApps(_ args: [String: Any], timer: PhaseTimer? = nil) async throws -> ToolResponse {
        let action = (args["action"] as? String)?.lowercased() ?? "list"
        if action == "list" {
            let windows = ax.listWindows(policy: policy)
            let list = windows.map { $0.toDict() }
            audit.record(tool: "cu_apps", windowId: nil, bundleId: nil, ok: true, method: "list", targetSummary: "count=\(list.count)", extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
            return ToolResponse(payload: [
                "ok": true,
                "action": "list",
                "count": list.count,
                "windows": list
            ])
        }

        if action == "open" {
            try checkKillLatch(for: "cu_apps(open)")
            input.watchdog.armKillOnly()
            let bundleId = (args["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = (args["app_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let background = (args["background"] as? Bool) ?? true
            let ephemeral = (args["ephemeral"] as? Bool) ?? false

            var appURL: URL?
            if let bid = bundleId, !bid.isEmpty {
                appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid)
            } else if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                if name.contains("/") || name.contains("..") || name.contains("\0") {
                    throw CUError(.invalidParams, "Invalid app_name '\(name)': path separators and traversal segments are forbidden.")
                }
                let candidates = [
                    "/System/Applications/\(name).app",
                    "/System/Applications/Utilities/\(name).app",
                    "/Applications/\(name).app"
                ]
                for c in candidates where FileManager.default.fileExists(atPath: c) {
                    appURL = URL(fileURLWithPath: c)
                    break
                }
            } else {
                throw CUError(.invalidParams, "cu_apps(action:'open') requires bundle_id or app_name.")
            }

            guard let resolvedURL = appURL else {
                throw CUError(.outOfScope, "Could not locate application for \(bundleId ?? appName ?? "unknown").")
            }

            let bundle = Bundle(url: resolvedURL)
            let resolvedBundleId = bundle?.bundleIdentifier ?? bundleId ?? ""
            let resolvedName = (bundle?.infoDictionary?["CFBundleName"] as? String) ?? appName ?? resolvedURL.deletingPathExtension().lastPathComponent
            let exePath = bundle?.executableURL?.path ?? resolvedURL.path

            if case .failure(let err) = policy.authorizeApp(
                pid: 0,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                executablePath: exePath,
                checkAncestry: false
            ) {
                throw err
            }

            if !background {
                try foregroundLock.acquire()
            }
            defer {
                if !background && scopedWindowId == nil {
                    foregroundLock.release()
                }
            }

            let preRunningApps: [NSRunningApplication] = {
                if resolvedBundleId.lowercased() == "com.google.chrome" {
                    return ChromeBridge.runningGUIChromeApps()
                }
                if !resolvedBundleId.isEmpty {
                    return NSRunningApplication.runningApplications(withBundleIdentifier: resolvedBundleId).filter { !$0.isTerminated }
                }
                return NSWorkspace.shared.runningApplications.filter {
                    !$0.isTerminated && ($0.localizedName?.lowercased() == resolvedName.lowercased())
                }
            }()
            let wasAlreadyRunning = !preRunningApps.isEmpty
            var preExistingWinIds = Set<CGWindowID>()
            for running in preRunningApps {
                preExistingWinIds.formUnion(ax.allWindowIds(forPid: running.processIdentifier))
            }

            let prevFrontApp: NSRunningApplication? = background ? AXEngine.liveFrontmostApp() : nil
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = !background
            cfg.addsToRecentItems = !background
            cfg.hides = false
            let launched = try await NSWorkspace.shared.openApplication(at: resolvedURL, configuration: cfg)

            if background, let prev = prevFrontApp, prev.processIdentifier != launched.processIdentifier,
               AXEngine.liveFrontmostApp()?.processIdentifier == launched.processIdentifier {
                prev.activate()
            }

            var matchedWindows: [WindowDescriptor] = []
            let maxPollSec: TimeInterval = (launched.activationPolicy == .regular) ? 4.0 : 0.6
            let deadline = Date().addingTimeInterval(maxPollSec)
            while Date() < deadline {
                let wins = ax.listWindows(policy: policy, filterPid: launched.processIdentifier)
                if !wins.isEmpty {
                    matchedWindows = wins
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            if background, let prev = prevFrontApp, prev.processIdentifier != launched.processIdentifier,
               AXEngine.liveFrontmostApp()?.processIdentifier == launched.processIdentifier {
                prev.activate()
            }

            var postLaunchIds = ax.allWindowIds(forPid: launched.processIdentifier)
            postLaunchIds.formUnion(matchedWindows.map(\.windowId))
            let newlyCreatedIds = postLaunchIds.subtracting(preExistingWinIds)
            ownedResources.recordAppLaunch(
                pid: launched.processIdentifier,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                launchDate: launched.launchDate,
                wasAlreadyRunning: wasAlreadyRunning,
                preExistingWindowIds: preExistingWinIds,
                ownedWindowIds: newlyCreatedIds,
                ephemeral: ephemeral
            )

            audit.record(tool: "cu_apps", windowId: matchedWindows.first?.windowId, bundleId: resolvedBundleId, ok: true, method: "open", targetSummary: resolvedName, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
            return ToolResponse(payload: [
                "ok": true,
                "action": "open",
                "bundle_id": resolvedBundleId,
                "app_name": resolvedName,
                "pid": Int(launched.processIdentifier),
                "background": background,
                "ephemeral": ephemeral,
                "was_already_running": wasAlreadyRunning,
                "owned_window_ids": newlyCreatedIds.map { Int($0) }.sorted(),
                "windows": matchedWindows.map { $0.toDict() }
            ])
        }

        if action == "close" {
            try checkKillLatch(for: "cu_apps(close)")
            let bundleId = (args["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pidParam = try parseStrictInt(args["pid"]).map { pid_t($0) }
            let winParam = try parseStrictInt(args["window_id"]).map { CGWindowID($0) }
            let scopeMode = ((args["scope"] as? String) ?? "auto").lowercased()
            guard ["auto", "window", "app"].contains(scopeMode) else {
                throw CUError(.invalidParams, "cu_apps(action:'close') scope must be 'auto', 'window', or 'app'.")
            }
            let allowUnowned = (args["allow_unowned"] as? Bool) ?? false

            let res = try await closeAppSafely(
                bundleId: bundleId,
                pid: pidParam,
                windowId: winParam,
                scopeMode: scopeMode,
                allowUnowned: allowUnowned
            )
            audit.record(tool: "cu_apps", windowId: winParam, bundleId: bundleId, ok: true, method: "close", targetSummary: scopeMode, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
            return ToolResponse(payload: res)
        }

        throw CUError(.invalidParams, "Unsupported cu_apps action '\(action)'. Expected 'list', 'open', or 'close'.")
    }

    private func extractPolicyContext(name: String, args: [String: Any], curBundleId: String) -> (bundleId: String?, domain: String?, action: String, riskTier: String) {
        let bundleId: String? = (name == "cu_chrome") ? "com.google.Chrome" : (curBundleId.isEmpty ? nil : curBundleId)

        func hostFromString(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
            return URL(string: candidate)?.host
        }

        var domain: String?
        if name == "cu_chrome" {
            domain = hostFromString(args["url"] as? String)
                ?? hostFromString(args["expected_url_contains"] as? String)
                ?? hostFromString(args["url_contains"] as? String)
            if domain == nil, let tid = (args["tab_id"] as? NSNumber)?.intValue {
                domain = hostFromString(ownedResources.ownedChromeTab(tid)?.lastAgentURL)
            }
        }

        let riskTier: String
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            if Self.readOnlyChromeActions.contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.look.rawValue
            } else if act == "upload_file" || act == "close_window" {
                riskTier = SecurityPolicy.ActionRiskTier.final.rawValue
            } else {
                riskTier = SecurityPolicy.ActionRiskTier.change.rawValue
            }
        } else if name == "cu_system" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            if ["volume_get", "dark_mode_get", "battery", "frontmost"].contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.look.rawValue
            } else if ["shutdown", "restart", "sleep", "lock_screen"].contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.final.rawValue
            } else {
                riskTier = SecurityPolicy.ActionRiskTier.change.rawValue
            }
        } else {
            let label = (args["label"] as? String)
                ?? (args["title"] as? String)
                ?? ((args["target"] as? [String: Any])?["label"] as? String)
            let combo = (args["combo"] as? String) ?? (args["keys"] as? String)
            riskTier = SecurityPolicy.classifyRiskTier(tool: name, label: label, keyCombo: combo).rawValue
        }

        return (bundleId, domain, name, riskTier)
    }

    private func handleScope(_ args: [String: Any], timer: PhaseTimer? = nil) throws -> ToolResponse {
        let widNum = (args["window_id"] as? NSNumber)?.uint32Value
        var wid = widNum.map { CGWindowID($0) }
        let bid = args["bundle_id"] as? String
        let chromeTabId = try parseStrictInt(args["chrome_tab_id"])
        var resolvedChromeWinId: Int? = nil
        if wid == nil, let chromeTabId {
            guard chromeTabId >= 1 else {
                throw CUError(.invalidParams, "cu_scope chrome_tab_id must be >= 1 (got \(chromeTabId)).")
            }
            if let proc = resolveChromeProcess(),
               let tabsOut = try? chromeBridge.tabs(),
               let tabItems = tabsOut["tabs"] as? [[String: Any]],
               let winItems = tabsOut["windows"] as? [[String: Any]],
               let matchedTab = tabItems.first(where: { ($0["tab_id"] as? Int) == chromeTabId }),
               let targetChromeWinId = matchedTab["chrome_window_id"] as? Int {
                resolvedChromeWinId = targetChromeWinId
                let cgWins = ax.listWindows(policy: policy, filterPid: proc.pid).map { ($0.windowId, $0.frame) }
                let chromeWins: [(chromeWindowId: Int, bounds: GlobalRect?)] = winItems.compactMap { entry in
                    guard let cwId = entry["chrome_window_id"] as? Int else { return nil }
                    var rect: GlobalRect?
                    if let arr = entry["bounds"] as? [Any], arr.count == 4 {
                        let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
                        if nums.count == 4 {
                            rect = GlobalRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                        }
                    }
                    return (cwId, rect)
                }
                let mapping = ChromeBridge.matchChromeWindowsToCGWindows(chromeWindows: chromeWins, cgWindows: cgWins)
                if let resolvedCG = mapping[targetChromeWinId] {
                    wid = resolvedCG
                }
            }
            if wid == nil {
                throw CUError(.outOfScope, "Chrome tab \(chromeTabId) could not be resolved to an open macOS Chrome window. Refresh cu_chrome(action:'tabs') and retry.")
            }
        }
        let sendToBack = (args["send_to_back"] as? Bool) ?? false
        let background = sendToBack ? true : ((args["background"] as? Bool) ?? false)
        let focus = background ? false : ((args["focus"] as? Bool) ?? true)

        let resolved = try ax.resolveWindow(windowId: wid, bundleId: bid, policy: policy)
        let desc = resolved.descriptor

        let taint = snapshotTaintState()
        if taint.detected && desc.bundleId.lowercased() != "com.google.chrome" && scopedBundleId?.lowercased() != desc.bundleId.lowercased() {
            try enforceConfirmGate(
                tool: "cu_scope",
                args: args,
                stateBinding: "taint:scope:\(desc.bundleId.lowercased()):\(desc.windowId)",
                reason: "Untrusted content contained prompt-injection signals (\(taint.signals.joined(separator: ", "))); confirm before switching native scope to '\(desc.bundleId)'.",
                preview: "cu_scope -> \(desc.bundleId) (\(desc.windowId))",
                extraDetails: ["injection_signals": taint.signals, "taint_origin": taint.origin ?? ""]
            )
        }

        var sendToBackResult: [String: Any]? = nil
        if sendToBack && background {
            if desc.bundleId.lowercased() == "com.google.chrome", (resolvedChromeWinId != nil || chromeTabId != nil) {
                sendToBackResult = (try? chromeBridge.sendWindowToBack(
                    chromeWindowId: resolvedChromeWinId,
                    tabId: chromeTabId,
                    fallbackPromoteApp: { self.ax.sendWindowToBack(targetPid: desc.pid, targetWindowId: desc.windowId, policy: self.policy) }
                )) ?? ax.sendWindowToBack(targetPid: desc.pid, targetWindowId: desc.windowId, policy: policy)
            } else {
                sendToBackResult = ax.sendWindowToBack(targetPid: desc.pid, targetWindowId: desc.windowId, policy: policy)
            }
        }

        let prevWindowId = scopedWindowId
        if focus || !background {
            try foregroundLock.acquire()
            if focus {
                input.focusAppAndWindow(pid: desc.pid, axWindow: resolved.axWindow)
            }
        } else {
            foregroundLock.release()
        }

        if let lt = leaseTable {
            try lt.acquireWindow(desc.windowId, clientId: clientId)
            if let oldWid = prevWindowId, oldWid != desc.windowId {
                lt.releaseWindow(oldWid, clientId: clientId)
            }
        }

        if let prevPid = scopedPid, prevPid != desc.pid {
            restoreEnhancedUI(excludingPid: desc.pid)
        }

        if let prevWid = prevWindowId, prevWid != desc.windowId {
            retainedSnapshots.clear()
        }
        let newEpoch = bumpEpoch()
        scopedWindowId = desc.windowId
        scopedPid = desc.pid
        scopedBundleId = desc.bundleId
        scopedAppName = desc.appName
        scopedAXWindow = resolved.axWindow
        scopedBackground = background
        scopedWebOnly = false
        if let ro = args["read_only"] as? Bool, ro {
            sessionReadOnly = true
        }
        watchdogTripped = false
        sessionReleasedByHardKill = false
        ownedResources.addOwnedWindow(pid: desc.pid, windowId: desc.windowId)
        input.watchdog.arm(
            coexist: background,
            scopedWindowId: desc.windowId,
            scopedPid: desc.pid,
            scopedFrame: desc.frame
        )

        _ = eventObserver.start(pid: desc.pid, axWindow: resolved.axWindow) { [weak self] in
            guard let self else { return }
            _ = self.bumpEpoch()
            if let wid = self.scopedWindowId, let pid = self.scopedPid, let axWin = self.scopedAXWindow {
                let updated = self.ax.copyFrame(axWin)
                self.input.watchdog.updateScopedFrame(updated)
                _ = wid; _ = pid
            }
        }

        let isBrowser = AXEngine.isBrowserOrElectron(desc.bundleId)
        var webHydrated = false
        if isBrowser {
            trackAndEnableEnhancedUI(pid: desc.pid)
            webHydrated = ax.hydrateWebArea(pid: desc.pid, axWindow: resolved.axWindow, timeoutMs: 350)
        }

        let refreshed = (try? ax.refreshWindowDescriptor(windowId: desc.windowId, pid: desc.pid, axWindow: resolved.axWindow, policy: policy)) ?? desc
        let snap = ax.captureSnapshot(
            windowId: refreshed.windowId,
            pid: refreshed.pid,
            axWindow: resolved.axWindow,
            epoch: newEpoch,
            maxNodes: 200,
            enableEnhancedUI: isBrowser,
            isBrowser: isBrowser
        )
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: snap.windowTitle, url: snap.urlHint) {
            clearScope()
            throw CUError(.needsHuman, sensitive, details: ["window_id": Int(refreshed.windowId)])
        }

        recordScreenSecrets(from: snap)
        lastSnapshot = snap
        lastSnapshotId = retainedSnapshots.store(snap)
        audit.record(tool: "cu_scope", windowId: refreshed.windowId, bundleId: refreshed.bundleId, ok: true, method: focus ? "scope+focus" : "scope", targetSummary: refreshed.title, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])

        var scopePayload: [String: Any] = [
            "ok": true,
            "epoch": newEpoch,
            "background": background,
            "state_hash": snap.stateHash,
            "snapshot_id": lastSnapshotId as Any,
            "ax_observer_active": eventObserver.isRunning,
            "event_tap_active": input.watchdog.tapActive,
            "window": refreshed.toDict(),
            "ax_node_count": snap.nodes.count,
            "focus_ref": snap.focusRef as Any
        ]
        if let sendToBackResult {
            scopePayload["send_to_back"] = sendToBackResult
        }
        if isBrowser {
            scopePayload["web_area_hydrated"] = webHydrated
        }
        if refreshed.bundleId == "com.google.Chrome" {
            scopePayload["routing_hint"] = "Google Chrome web content detected: prefer cu_chrome(action:'tabs'|'extract_page'|'dom_snapshot'|'eval'|'upload_file') for page content and web interactions; reserve cu_observe for native Chrome UI or modal dialogs."
        }
        return ToolResponse(payload: scopePayload)
    }

    private func handleObserve(_ args: [String: Any]) async throws -> ToolResponse {
        // Zero-IPC progressive reads over a retained AX snapshot (NOCA search/expand/inspect/read_text).
        let searchArg = args["search"] as? String
        let expandRef = args["expand_ref"] as? String
        let inspectRef = args["inspect_ref"] as? String
        let readTextRef = args["read_text_ref"] as? String
        let explicitSnapId = args["snapshot_id"] as? String
        if explicitSnapId != nil || searchArg != nil || expandRef != nil || inspectRef != nil || readTextRef != nil {
            try checkKillLatch(for: "cu_observe")
            guard let entry = retainedSnapshots.lookup(snapshotId: explicitSnapId) else {
                throw CUError(.staleRef, "No active retained snapshot found (expired or not captured). Run cu_observe(mode:'ax') first.")
            }
            if let activeWid = scopedWindowId, entry.snapshot.windowId != activeWid {
                throw CUError(.staleRef, "Retained snapshot belongs to window \(entry.snapshot.windowId), not active scoped window \(activeWid).")
            }
            let snap = entry.snapshot
            var payload: [String: Any] = [
                "ok": true,
                "from_retained_snapshot": true,
                "snapshot_id": entry.snapshotId,
                "epoch": snap.epoch,
                "state_hash": snap.stateHash,
                "window_id": Int(snap.windowId)
            ]
            if let q = searchArg {
                let roleFilter = args["role_filter"] as? String
                let offset = (args["offset"] as? NSNumber)?.intValue ?? 0
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
                let res = RetainedAXStore.search(in: snap, query: q, roleFilter: roleFilter, offset: offset, limit: limit)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "search"
            } else if let ref = expandRef {
                let depth = (args["expand_depth"] as? NSNumber)?.intValue ?? 2
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 100
                let res = try RetainedAXStore.expand(in: snap, ref: ref, depth: depth, limit: limit)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "expand"
            } else if let ref = inspectRef {
                let res = try RetainedAXStore.inspect(in: snap, ref: ref)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "inspect"
            } else if let ref = readTextRef {
                let offset = (args["offset"] as? NSNumber)?.intValue ?? 0
                let length = (args["length"] as? NSNumber)?.intValue ?? 4096
                let res = try RetainedAXStore.readText(in: snap, ref: ref, offset: offset, length: length)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "read_text"
            } else {
                let limit = max(1, min(400, (args["limit"] as? NSNumber)?.intValue ?? 150))
                let offset = max(0, (args["offset"] as? NSNumber)?.intValue ?? 0)
                let slice = offset < snap.nodes.count ? Array(snap.nodes[offset..<min(snap.nodes.count, offset + limit)]) : []
                payload["operation"] = "page"
                payload["ax_lines"] = slice.map { $0.compactLine }
                payload["ax_count"] = slice.count
                payload["retained_count"] = snap.nodes.count
                payload["offset"] = offset
                payload["complete"] = (offset + slice.count) >= snap.nodes.count
            }
            return ToolResponse(payload: payload)
        }

        if let widNum = (args["window_id"] as? NSNumber)?.uint32Value {
            let wid = CGWindowID(widNum)
            if scopedWindowId != wid {
                let keepBg = scopedWindowId != nil ? scopedBackground : true
                _ = try handleScope(["window_id": widNum, "focus": false, "background": keepBg])
            }
        }
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()

        let clock = ContinuousClock()
        let t0 = clock.now
        let mode = ((args["mode"] as? String) ?? "ax").lowercased()
        let query = args["query"] as? String
        let maxNodes = max(10, min(400, (args["max_nodes"] as? NSNumber)?.intValue ?? 150))
        let verbose = (args["verbose"] as? Bool) ?? false
        let grid = (args["grid"] as? Bool) ?? false
        let format = (args["format"] as? String) ?? "jpeg"
        let inlineImage = (args["inline_image"] as? Bool) ?? true
        let enableEnhancedUI = (args["enable_enhanced_ui"] as? Bool) ?? false
        let webOnly = (args["web_only"] as? Bool) ?? false
        let diffMode = (args["diff"] as? Bool) ?? false
        let includeMenus = (args["include_menus"] as? Bool) ?? false
        let allowCache = (args["cache"] as? Bool) ?? true
        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        scopedWebOnly = webOnly

        let optionsKey = "\(webOnly)|\(includeMenus)|\(query ?? "")|\(verbose)|\(maxNodes)"
        let curObsSeq = eventObserver.currentSequence()
        let curObsCount = eventObserver.notificationCount()
        let nowAbs = CFAbsoluteTimeGetCurrent()

        if mode == "ax", allowCache,
           eventObserver.isRunning,
           curObsCount > 0,
           curObsSeq == lastSnapshotObserverSeq,
           lastSnapshotTime > lastMutationTime,
           (nowAbs - lastSnapshotTime) < 0.250,
           optionsKey == lastSnapshotOptionsKey,
           let prev = lastSnapshot,
           prev.windowId == scope.descriptor.windowId,
           let prevBounds = lastSnapshotBounds,
           abs(prevBounds.x - scope.descriptor.frame.x) <= 1.0,
           abs(prevBounds.y - scope.descriptor.frame.y) <= 1.0,
           abs(prevBounds.width - scope.descriptor.frame.width) <= 1.0,
           abs(prevBounds.height - scope.descriptor.frame.height) <= 1.0 {
            var cachedPayload: [String: Any] = [
                "ok": true,
                "mode": mode,
                "cached": true,
                "epoch": prev.epoch,
                "state_hash": prev.stateHash,
                "snapshot_id": lastSnapshotId as Any,
                "window_id": Int(scope.descriptor.windowId),
                "bundle_id": scope.descriptor.bundleId,
                "window_title": SecurityPolicy.sanitizeWindowTitle(prev.windowTitle, allowed: true).title,
                "window_frame": prev.windowFrame.toArray(),
                "focus_ref": prev.focusRef as Any,
                "secret_fields_redacted": prev.secretCount,
                "web_only": webOnly,
                "web_root_found": prev.webRootFound,
                "include_menus": includeMenus,
                "ax_count": prev.nodes.count,
                "ax_truncated": prev.truncated,
                "ax_visited": prev.visitedCount
            ]
            if diffMode {
                cachedPayload["diff_applied"] = true
                cachedPayload["diff_from_epoch"] = prev.epoch
                cachedPayload["unchanged"] = true
                cachedPayload["ax_diff"] = [] as [String]
                cachedPayload["ax_diff_count"] = 0
            } else {
                cachedPayload["diff_applied"] = false
                cachedPayload["ax_lines"] = prev.nodes.map { $0.compactLine }
            }
            let d = t0.duration(to: clock.now)
            let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
            cachedPayload["os_ms"] = (ms * 1000.0).rounded() / 1000.0
            return ToolResponse(payload: cachedPayload)
        }

        if enableEnhancedUI || (webOnly && isBrowser) {
            trackAndEnableEnhancedUI(pid: scope.descriptor.pid)
        }
        if webOnly && isBrowser {
            _ = ax.hydrateWebArea(pid: scope.descriptor.pid, axWindow: scope.axWindow, timeoutMs: 350)
        }

        let prevSnap = lastSnapshot
        let newEpoch = bumpEpoch()
        let retainCap = (query == nil) ? max(maxNodes, 600) : maxNodes
        let snap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: newEpoch,
            query: query,
            maxNodes: retainCap,
            verbose: verbose,
            enableEnhancedUI: enableEnhancedUI,
            webOnly: webOnly,
            isBrowser: isBrowser,
            includeMenus: includeMenus
        )
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: snap.windowTitle, url: snap.urlHint) {
            throw CUError(.needsHuman, sensitive, details: ["window_id": Int(scope.descriptor.windowId)])
        }
        recordScreenSecrets(from: snap)
        lastSnapshot = snap
        let snapId = retainedSnapshots.store(snap)
        lastSnapshotId = snapId
        lastSnapshotTime = CFAbsoluteTimeGetCurrent()
        lastSnapshotObserverSeq = eventObserver.currentSequence()
        lastSnapshotOptionsKey = optionsKey
        lastSnapshotBounds = scope.descriptor.frame

        var payload: [String: Any] = [
            "ok": true,
            "mode": mode,
            "epoch": newEpoch,
            "state_hash": snap.stateHash,
            "snapshot_id": snapId,
            "retained_count": snap.nodes.count,
            "window_id": Int(scope.descriptor.windowId),
            "bundle_id": scope.descriptor.bundleId,
            "window_title": SecurityPolicy.sanitizeWindowTitle(snap.windowTitle, allowed: true).title,
            "window_frame": snap.windowFrame.toArray(),
            "focus_ref": snap.focusRef as Any,
            "secret_fields_redacted": snap.secretCount,
            "web_only": webOnly,
            "web_root_found": snap.webRootFound,
            "include_menus": includeMenus
        ]
        OutputGuard.attachTaintMetadata(&payload, source: "ax_tree")
        if scope.descriptor.bundleId == "com.google.Chrome" {
            payload["routing_hint"] = "Google Chrome web content detected: prefer cu_chrome(action:'tabs'|'extract_page'|'dom_snapshot'|'eval'|'upload_file') for page content and web interactions; reserve cu_observe for native Chrome UI or modal dialogs."
        }
        if let urlHint = snap.urlHint, !urlHint.isEmpty {
            payload["url_hint"] = urlHint
        }

        if mode == "ax" || mode == "both" {
            if diffMode, let prev = prevSnap, prev.windowId == snap.windowId {
                let diffLines = AXEngine.diff(before: prev, after: snap, cap: maxNodes)
                payload["diff_applied"] = true
                payload["diff_from_epoch"] = prev.epoch
                payload["ax_diff"] = diffLines
                payload["ax_diff_count"] = diffLines.count
                payload["ax_count"] = snap.nodes.count
            } else {
                payload["diff_applied"] = false
                payload["ax_lines"] = snap.nodes.prefix(maxNodes).map { $0.compactLine }
                payload["ax_count"] = min(snap.nodes.count, maxNodes)
            }
            payload["ax_truncated"] = snap.truncated || snap.nodes.count > maxNodes
            payload["ax_visited"] = snap.visitedCount
            if snap.windowFrame.width >= 200 && snap.windowFrame.height >= 200 && snap.nodes.count <= 3 && !snap.webRootFound {
                payload["ax_sparse"] = true
                payload["grounding_hint"] = "AX tree is sparse (<=3 nodes in window >=200x200). Re-observe with mode:'both', som:true or mode:'ocr' to ground custom canvas/WebGL controls."
            }
        }

        var imageBase64: String?
        var imageMime: String?

        if mode == "image" || mode == "ocr" || mode == "both" {
            var roiInWindow: WindowRect?
            if let zoomRef = (args["zoom_ref"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !zoomRef.isEmpty {
                guard let node = snap.nodes.first(where: { $0.ref == zoomRef }) else {
                    throw CUError(.staleRef, "Unknown zoom_ref '\(zoomRef)' in current AX snapshot.")
                }
                let pad = max(0.0, min(200.0, (args["zoom_pad"] as? NSNumber)?.doubleValue ?? 24.0))
                let localX = node.frame.x - snap.windowFrame.x - pad
                let localY = node.frame.y - snap.windowFrame.y - pad
                let clampedX = max(0.0, localX)
                let clampedY = max(0.0, localY)
                let maxW = max(1.0, snap.windowFrame.width - clampedX)
                let maxH = max(1.0, snap.windowFrame.height - clampedY)
                let roiW = min(maxW, node.frame.width + pad * 2.0 + min(0.0, localX))
                let roiH = min(maxH, node.frame.height + pad * 2.0 + min(0.0, localY))
                roiInWindow = CoordinateSpace.windowRect(x: clampedX, y: clampedY, width: max(1.0, roiW), height: max(1.0, roiH))
            } else if let regionArr = args["region"] as? [Any], regionArr.count == 4 {
                let nums = regionArr.compactMap { ($0 as? NSNumber)?.doubleValue }
                guard nums.count == 4 else {
                    throw CUError(.invalidParams, "region must be [x, y, width, height].")
                }
                if let sourceImageId = args["image_id"] as? String {
                    guard let prevTransform = imageTransforms[sourceImageId] else {
                        throw CUError(.staleImage, "Unknown or expired image_id '\(sourceImageId)' for zoom ROI.")
                    }
                    let imgRect = CoordinateSpace.imageRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                    roiInWindow = try prevTransform.subROI(imageRect: imgRect)
                } else {
                    roiInWindow = CoordinateSpace.windowRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                }
            }

            let mutTime = stateLock.withLock { lastMutationTime }
            let dirtyCrops = (args["dirty_crops"] as? Bool) ?? false
            let somEnabled = (args["som"] as? Bool) ?? false
            let somNodes: [(ref: String, rect: GlobalRect)] = somEnabled ? snap.nodes.compactMap { node in
                guard !node.isSecret, node.frame.width >= 8, node.frame.height >= 8 else { return nil }
                // Pre-exclude nodes intersecting any secret rect; CaptureEngine also redacts secrets AFTER drawing SOM.
                if snap.secretRects.contains(where: { sr in
                    node.frame.x < sr.maxX && node.frame.maxX > sr.x && node.frame.y < sr.maxY && node.frame.maxY > sr.y
                }) {
                    return nil
                }
                return (ref: node.ref, rect: node.frame)
            } : []
            let cap = try await capture.captureWindow(
                windowId: scope.descriptor.windowId,
                windowFrame: snap.windowFrame,
                windowEpoch: newEpoch,
                roiInWindow: roiInWindow,
                maxEdge: 1568,
                format: format,
                grid: grid,
                secretRects: snap.secretRects,
                lastMutationTime: mutTime,
                dirtyCrops: dirtyCrops,
                somNodes: somNodes
            )
            stateLock.withLock {
                imageTransforms[cap.imageId] = cap.transform
                sessionCapturePaths.append(cap.imagePath)
            }

            var imageDict: [String: Any] = [
                "image_id": cap.imageId,
                "image_path": cap.imagePath,
                "mime_type": cap.mimeType,
                "width": cap.width,
                "height": cap.height,
                "capture_source": cap.captureSource,
                "pixel_secrets_redacted": cap.redactedSecretCount,
                "transform": cap.transform.toMetadataDict()
            ]
            if somEnabled {
                imageDict["som_count"] = cap.somCount
            }
            if !cap.dirtyRegions.isEmpty {
                imageDict["dirty_regions"] = cap.dirtyRegions.map { $0.toArray() }
            }
            payload["image"] = imageDict

            if mode == "ocr" || mode == "both" {
                let boxes = try capture.runOCR(cgImage: cap.cgImage)
                payload["ocr"] = boxes.map { $0.toDict() }
                payload["ocr_count"] = boxes.count
                let ocrJoined = boxes.map(\.text).joined(separator: " ")
                let hits = OutputGuard.annotateInjectionSignals(&payload, text: ocrJoined)
                if !hits.isEmpty {
                    recordPromptInjectionTaint(origin: snap.urlHint ?? scope.descriptor.bundleId, signals: hits)
                }
            }

            if inlineImage && (mode == "image" || mode == "both") {
                imageBase64 = cap.base64Data
                imageMime = cap.mimeType
            }
        } else if mode != "ax" {
            throw CUError(.invalidParams, "Unsupported observe mode '\(mode)'. Expected ax, image, ocr, or both.")
        }

        let d = t0.duration(to: clock.now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        payload["os_ms"] = (ms * 1000.0).rounded() / 1000.0

        audit.record(tool: "cu_observe", windowId: scope.descriptor.windowId, bundleId: scope.descriptor.bundleId, ok: true, method: mode, targetSummary: "epoch=\(newEpoch)", extra: ["timing_ms": (ms * 100.0).rounded() / 100.0])
        return ToolResponse(payload: payload, imageBase64: imageBase64, imageMimeType: imageMime)
    }

    private func handleRun(_ args: [String: Any], intermediateStateChanged: inout Bool, timer: PhaseTimer? = nil) throws -> ToolResponse {
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()

        let includeMenus = ((args["include_menus"] as? Bool) ?? false) || ActionRunner.rawStepsTargetMenu(args["steps"])
        var initialSnap = ensureSnapshot(for: scope, includeMenus: includeMenus)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &initialSnap)
        var runArgs = args
        let recipeName = (args["recipe"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rName = recipeName, !rName.isEmpty,
           let stored = recipeStore.load(bundleId: scope.descriptor.bundleId, name: rName),
           !stored.demoted,
           let rawSteps = stored.steps {
            let paramDict = (args["params"] as? [String: Any]) ?? [:]
            var strParams: [String: String] = [:]
            for (k, v) in paramDict { strParams[k] = "\(v)" }
            let rendered = RecipeStore.renderSteps(rawSteps, params: strParams)
            if let encoded = try? JSONEncoder().encode(rendered),
               let jsonArr = try? JSONSerialization.jsonObject(with: encoded) {
                runArgs["steps"] = jsonArr
            }
        }

        let initialEpoch = currentEpoch()
        let res = try runner.execute(
            rawArgs: runArgs,
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            bundleId: scope.descriptor.bundleId,
            axWindow: scope.axWindow,
            initialEpoch: initialEpoch,
            initialSnapshot: initialSnap,
            imageTransforms: imageTransforms,
            epochProvider: { [weak self] in self?.currentEpoch() ?? initialEpoch },
            epochBumper: { [weak self] in self?.bumpEpoch() ?? (initialEpoch + 1) },
            background: scopedBackground,
            webOnly: scopedWebOnly,
            includeMenus: includeMenus,
            topmostWindowProvider: liveTopmostWindowProvider(),
            isCancelled: { [weak self] in self?.isCancelRequested() ?? false }
        )
        if let rName = recipeName, !rName.isEmpty {
            if res.isError {
                recipeStore.demote(bundleId: scope.descriptor.bundleId, name: rName, reason: (res.payload["error_code"] as? String) ?? "RUN_FAILED")
            } else {
                recipeStore.recordSuccess(bundleId: scope.descriptor.bundleId, name: rName)
            }
        }
        if !res.isError, let saveName = (args["recipe_save"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !saveName.isEmpty,
           let stepsObj = runArgs["steps"],
           let sData = try? JSONSerialization.data(withJSONObject: stepsObj),
           let decodedSteps = try? JSONDecoder().decode([CompiledStep].self, from: sData) {
            try? recipeStore.save(StoredRecipe(
                name: saveName,
                bundleId: scope.descriptor.bundleId,
                kind: "cu_run",
                params: Array(((args["params"] as? [String: Any]) ?? [:]).keys).sorted(),
                steps: decodedSteps
            ))
        }
        lastSnapshot = res.finalSnapshot
        intermediateStateChanged = res.intermediateStateChanged
        if res.hardKilled || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
        } else if (res.payload["error_code"] as? String) == CUErrorCode.userTookOver.rawValue {
            watchdogTripped = true
            ownedResources.pinAll(reason: "USER_TOOK_OVER")
        } else if (res.payload["error_code"] as? String) == CUErrorCode.needsHuman.rawValue ||
                  (res.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue {
            ownedResources.pinAll(reason: (res.payload["error_code"] as? String) ?? "NEEDS_HUMAN")
        } else if (res.payload["error_code"] as? String) == CUErrorCode.focusEscapedToDeniedApp.rawValue {
            clearScope()
        }
        var runAuditExtra: [String: Any] = ["steps_executed": res.payload["steps_executed"] ?? 0]
        if let ms = timer?.snapshot()["total"] {
            runAuditExtra["timing_ms"] = (ms * 100.0).rounded() / 100.0
        }
        audit.record(
            tool: "cu_run",
            windowId: scope.descriptor.windowId,
            bundleId: scope.descriptor.bundleId,
            ok: !res.isError,
            method: "run",
            errorCode: res.isError ? (res.payload["error_code"] as? String) : nil,
            targetSummary: "steps=\(res.payload["steps_executed"] ?? 0)",
            extra: runAuditExtra
        )
        return ToolResponse(payload: res.payload, isError: res.isError)
    }

    private func handleClick(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let buttonRaw = ((args["button"] as? String) ?? "left").lowercased()
        guard let button = MouseButtonType(rawValue: buttonRaw) else {
            throw CUError(.invalidParams, "Invalid mouse button '\(buttonRaw)'. Expected left, right, or middle.")
        }
        let count = max(1, min(3, (args["count"] as? NSNumber)?.intValue ?? 1))
        let modList = (args["mods"] as? [String]) ?? []
        let modFlags = try KeyMap.parseModifiers(modList)
        let preferAX = (args["prefer_ax"] as? Bool) ?? true
        let dryRun = (args["dry_run"] as? Bool) ?? false

        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        var method = "cgevent"
        var resolvedTarget = ""
        var clickedRef: String?

        if let ref = args["ref"] as? String {
            clickedRef = ref
            let (node, axEl) = try resolveRef(ref, in: beforeSnap)
            let dialogCtx = AXEngine.dialogContextText(for: node, in: beforeSnap)
            if let destructive = SecurityPolicy.destructiveActionReason(label: node.bestLabel, keyCombo: nil, dialogContext: dialogCtx) {
                if !dryRun {
                    try enforceConfirmGate(
                        tool: "cu_click",
                        args: args,
                        stateBinding: "native:\(scope.descriptor.bundleId):\(beforeSnap.stateHash)",
                        reason: destructive,
                        preview: "cu_click(\(ref): \(node.bestLabel))",
                        extraDetails: ["ref": ref, "label": node.bestLabel]
                    )
                }
            }
            resolvedTarget = "\(ref) (\(node.bestLabel.isEmpty ? node.role : node.bestLabel))"

            if dryRun {
                let tier = SecurityPolicy.classifyRiskTier(tool: "cu_click", label: node.bestLabel, dialogContext: dialogCtx)
                return ToolResponse(payload: [
                    "ok": true,
                    "dry_run": true,
                    "risk_tier": tier.rawValue,
                    "would_execute": "cu_click",
                    "target": resolvedTarget,
                    "method": (args["ax_action"] as? String).map { "ax_action:\($0)" } ?? (preferAX ? "ax_primary_or_cgevent" : "cgevent_at_ref")
                ])
            }

            if let requestedAction = (args["ax_action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !requestedAction.isEmpty {
                guard let executed = ax.performAction(axEl, named: requestedAction, availableActions: node.actions) else {
                    throw CUError(
                        .actionFailed,
                        "AX action '\(requestedAction)' failed or is unavailable on '\(ref)'. Advertised actions: \(node.actions.joined(separator: ", "))."
                    )
                }
                method = "ax_action:\(executed)"
                input.watchdog.markSyntheticEvent()
            } else if preferAX && button == .left && count == 1 && modFlags.isEmpty,
                      let axMethod = ax.performPrimaryAXAction(axEl, availableActions: node.actions) {
                method = axMethod
                input.watchdog.markSyntheticEvent()
            } else {
                try requireForegroundAccess(for: "cu_click CGEvent fallback")
                let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
                let effectiveFrame = liveFrame ?? scope.descriptor.frame
                let pt = CUSession.translatedPoint(node.frame.center, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
                try validatePointInWindow(pt, windowFrame: effectiveFrame)
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
                try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
                try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
                method = "cgevent_at_ref"
            }
        } else {
            try requireForegroundAccess(for: "cu_click pixel coordinates")
            let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
            let effectiveFrame = liveFrame ?? scope.descriptor.frame
            let isRelative = (args["relative"] as? Bool) == true
            let rawPt = try resolvePixelTarget(args: args, prefix: "", scope: scope, windowFrameOverride: effectiveFrame)
            let pt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            try validatePointInWindow(pt, windowFrame: effectiveFrame)
            resolvedTarget = "point(\(Int(pt.x.rounded())),\(Int(pt.y.rounded())))"
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
            try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
            method = isRelative ? "cgevent_relative" : "cgevent_pixel"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_click",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: resolvedTarget,
            startedAt: t0,
            obsWait: obsWait,
            targetRef: clickedRef
        )
    }

    private func handleType(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let text = args["text"] as? String else {
            throw CUError(.invalidParams, "cu_type requires 'text'.")
        }
        let mode = ((args["mode"] as? String) ?? "auto").lowercased()
        let clearFirst = (args["clear_first"] as? Bool) ?? false

        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        var targetNode: AXNodeInfo?
        var targetAX: AXUIElement?
        if let ref = args["ref"] as? String {
            let resolved = try resolveRef(ref, in: beforeSnap)
            targetNode = resolved.node
            targetAX = resolved.el
        } else if let fRef = beforeSnap.focusRef, let resolved = try? resolveRef(fRef, in: beforeSnap) {
            targetNode = resolved.node
            targetAX = resolved.el
        }

        if let node = targetNode, node.isSecret {
            throw CUError(
                .secretFieldBlocked,
                "Refusing to type into secret/password element \(node.ref) (\(node.bestLabel)). Ask the human to enter credentials directly.",
                details: ["ref": node.ref]
            )
        }

        let isBg = scopedBackground
        try InputEngine.validateTypeMode(mode, background: isBg)
        let dryRun = (args["dry_run"] as? Bool) ?? false
        if dryRun {
            let resolvedDry = targetNode.map { "\($0.ref) (\($0.bestLabel.isEmpty ? $0.role : $0.bestLabel))" } ?? "focused_window"
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "risk_tier": SecurityPolicy.ActionRiskTier.change.rawValue,
                "would_execute": "cu_type",
                "target": resolvedDry,
                "char_count": text.count,
                "mode": mode
            ])
        }
        if !isBg {
            try foregroundLock.acquire()
        }

        let resolvedTarget = targetNode.map { "\($0.ref) (\($0.bestLabel.isEmpty ? $0.role : $0.bestLabel))" } ?? "focused_window"
        var method = mode

        var bgFocused = false
        if isBg {
            if let el = targetAX {
                bgFocused = ax.performFocus(el) || ax.isElementFocused(el)
            }
        } else if let node = targetNode, let el = targetAX {
            let focused = ax.performFocus(el)
            if !focused && node.frame.width >= 4 && node.frame.height >= 4 {
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
                try input.click(at: node.frame.center, button: .left, count: 1, modifiers: [], restoreCursor: true)
            } else {
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            }
        } else {
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        }

        // In auto mode, try verified AXSetValue atomically first even when clear_first is true.
        var usedAutoSetValue = false
        if mode == "auto", let el = targetAX {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
                if ax.performSetValue(el, text: text),
                   let currentVal = ax.readValue(el), currentVal == text {
                    usedAutoSetValue = true
                    method = "ax_set_value"
                }
            }
        }

        if !usedAutoSetValue && clearFirst {
            if isBg {
                guard bgFocused else {
                    throw CUError(.actionFailed, "Background clear_first refused: target element did not accept AX focus.")
                }
                try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: "cmd+a")
                usleep(12_000)
                try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: "delete")
                usleep(12_000)
            } else {
                try input.pressKeyCombo("cmd+a")
                usleep(12_000)
                try input.pressKeyCombo("delete")
                usleep(12_000)
            }
        }

        if !usedAutoSetValue {
            switch mode {
            case "set_value":
                guard let el = targetAX else {
                    throw CUError(.invalidParams, "mode='set_value' requires a valid 'ref' (or focused AX element).")
                }
                guard ax.performSetValue(el, text: text) else {
                    throw CUError(.actionFailed, "AXSetValue failed on \(resolvedTarget).")
                }
                method = "ax_set_value"
            case "keys":
                if isBg {
                    try input.typeUnicodeTextBackground(pid: scope.descriptor.pid, text)
                    method = "post_to_pid_keys"
                } else {
                    try input.typeUnicodeText(text)
                    method = "cgevent_keys"
                }
            case "paste":
                try input.pasteTextPreservingClipboard(text)
                method = "paste_clipboard_restored"
            case "auto":
                if isBg {
                    try input.typeUnicodeTextBackground(pid: scope.descriptor.pid, text)
                    method = "post_to_pid_keys"
                } else {
                    let needsPaste = text.count > 48 || text.contains("\n") || !text.unicodeScalars.allSatisfy({ $0.isASCII })
                    if needsPaste {
                        try input.pasteTextPreservingClipboard(text)
                        method = "paste_clipboard_restored"
                    } else {
                        try input.typeUnicodeText(text)
                        method = "cgevent_keys"
                    }
                }
            default:
                throw CUError(.invalidParams, "Invalid type mode '\(mode)'. Expected auto, set_value, keys, or paste.")
            }
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 15)
        return try finalizeMutation(
            tool: "cu_type",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: resolvedTarget,
            startedAt: t0,
            obsWait: obsWait,
            auditExtra: ["char_count": text.count]
        )
    }

    private func handleKey(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let combo = args["combo"] as? String, !combo.isEmpty else {
            throw CUError(.invalidParams, "cu_key requires 'combo' (e.g. 'cmd+s', 'return', 'escape').")
        }
        let repeatCount = max(1, min(20, (args["repeat"] as? NSNumber)?.intValue ?? 1))
        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)

        if let destructive = SecurityPolicy.destructiveActionReason(label: nil, keyCombo: combo) {
            if !((args["dry_run"] as? Bool) ?? false) {
                try enforceConfirmGate(
                    tool: "cu_key",
                    args: args,
                    stateBinding: "native:\(scope.descriptor.bundleId):\(beforeSnap.stateHash)",
                    reason: destructive,
                    preview: "cu_key(\(combo) x\(repeatCount))",
                    extraDetails: ["combo": combo]
                )
            }
        }
        let dryRun = (args["dry_run"] as? Bool) ?? false
        if dryRun {
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "risk_tier": SecurityPolicy.classifyRiskTier(tool: "cu_key", keyCombo: combo).rawValue,
                "would_execute": "cu_key",
                "combo": combo,
                "repeat": repeatCount
            ])
        }

        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        let method: String
        if scopedBackground {
            try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: combo, repeatCount: repeatCount)
            method = "post_to_pid_key"
        } else {
            try foregroundLock.acquire()
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try input.pressKeyCombo(combo, repeatCount: repeatCount)
            method = "cgevent_key"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_key",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: "\(combo) x\(repeatCount)",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleScroll(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let dx = Int32((args["dx"] as? NSNumber)?.intValue ?? 0)
        let dy = Int32((args["dy"] as? NSNumber)?.intValue ?? -240)
        let beforeSnap = ensureSnapshot(for: scope)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
        let effectiveFrame = liveFrame ?? scope.descriptor.frame

        let point: GlobalPoint
        let targetDesc: String
        if let ref = args["ref"] as? String {
            let (node, _) = try resolveRef(ref, in: beforeSnap)
            point = CUSession.translatedPoint(node.frame.center, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            targetDesc = "\(ref) center"
        } else if args["image_id"] != nil || ((args["relative"] as? Bool) == true) {
            let isRelative = (args["relative"] as? Bool) == true
            let rawPt = try resolvePixelTarget(args: args, prefix: "", scope: scope, windowFrameOverride: effectiveFrame)
            point = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            targetDesc = isRelative ? "relative_point" : "image_point"
        } else if let xNum = args["x"] as? NSNumber, let yNum = args["y"] as? NSNumber {
            point = CoordinateSpace.globalPoint(x: xNum.doubleValue, y: yNum.doubleValue)
            targetDesc = "global_point(\(Int(point.x)),\(Int(point.y)))"
        } else {
            point = effectiveFrame.center
            targetDesc = "window_center"
        }

        try validatePointInWindow(point, windowFrame: effectiveFrame)
        let method: String
        if scopedBackground {
            try input.scrollBackground(pid: scope.descriptor.pid, dx: dx, dy: dy, at: point)
            method = "post_to_pid_scroll"
        } else {
            try foregroundLock.acquire()
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try input.scroll(at: point, dx: dx, dy: dy, restoreCursor: true)
            method = "cgevent_scroll"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_scroll",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: "\(targetDesc) dx=\(dx) dy=\(dy)",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleDrag(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let durationMs = (args["duration_ms"] as? NSNumber)?.intValue ?? 200
        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        try requireForegroundAccess(for: "cu_drag")
        let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
        let effectiveFrame = liveFrame ?? scope.descriptor.frame
        let isRelative = (args["relative"] as? Bool) == true

        let fromPt: GlobalPoint
        if let ref = args["from_ref"] as? String {
            let rawPt = try resolveRef(ref, in: beforeSnap).node.frame.center
            fromPt = CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        } else {
            let rawPt = try resolvePixelTarget(args: args, prefix: "from_", scope: scope, windowFrameOverride: effectiveFrame)
            fromPt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        }

        let toPt: GlobalPoint
        if let ref = args["to_ref"] as? String {
            let rawPt = try resolveRef(ref, in: beforeSnap).node.frame.center
            toPt = CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        } else {
            let rawPt = try resolvePixelTarget(args: args, prefix: "to_", scope: scope, windowFrameOverride: effectiveFrame)
            toPt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        }

        try validatePointInWindow(fromPt, windowFrame: effectiveFrame)
        try validatePointInWindow(toPt, windowFrame: effectiveFrame)

        try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        try CUSession.validatePointUnoccluded(point: fromPt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
        try input.drag(from: fromPt, to: toPt, durationMs: durationMs, restoreCursor: true)

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 15)
        return try finalizeMutation(
            tool: "cu_drag",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: "cgevent_drag",
            resolvedTarget: "(\(Int(fromPt.x)),\(Int(fromPt.y)))->(\(Int(toPt.x)),\(Int(toPt.y)))",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleWait(_ args: [String: Any]) async throws -> ToolResponse {
        let scope: (descriptor: WindowDescriptor, axWindow: AXUIElement)
        do {
            scope = try requireActiveScope()
        } catch let err as CUError where err.code == .outOfScope {
            if ownedResources.ephemeralUnpinnedChromeTabCount() > 0 {
                throw CUError(
                    .outOfScope,
                    "\(err.message) For Chrome tabs without a native window scope, use cu_chrome(expect: {selector_exists|text_contains|url_contains, timeout_ms}) or cu_script(sleep) instead."
                )
            }
            throw err
        }
        let textMatch = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refExists = args["ref_exists"] as? String
        let refGone = args["ref_gone"] as? String
        let titleContains = (args["window_title_contains"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let idleMs = (args["idle_ms"] as? NSNumber)?.intValue
        let timeoutMs = max(50, min(30_000, (args["timeout_ms"] as? NSNumber)?.intValue ?? 5000))
        let pollMs = max(25, min(1000, (args["poll_ms"] as? NSNumber)?.intValue ?? 50))

        guard textMatch != nil || refExists != nil || refGone != nil || titleContains != nil || idleMs != nil else {
            throw CUError(.invalidParams, "cu_wait requires at least one predicate: text, ref_exists, ref_gone, window_title_contains, or idle_ms.")
        }

        let initialWaitSnap = lastSnapshot
        let refExistsIdentity = refExists.flatMap { AXEngine.resolveRefIdentity($0, in: initialWaitSnap) }
        let refGoneIdentity = refGone.flatMap { AXEngine.resolveRefIdentity($0, in: initialWaitSnap) }

        let start = Date()
        let deadline = start.addingTimeInterval(Double(timeoutMs) / 1000.0)
        var lastIdleDiffSnap: AXSnapshot?
        var idleSince: Date?

        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        while true {
            try checkCancelled()
            try input.watchdog.checkForUserTakeover()
            let seqBefore = eventObserver.currentSequence()
            let newEpoch = bumpEpoch()
            let snap = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: newEpoch,
                maxNodes: 200,
                webOnly: scopedWebOnly,
                isBrowser: isBrowser
            )
            recordScreenSecrets(from: snap)
            lastSnapshot = snap

            var satisfied = true
            var matchedDetail: String?

            if let t = textMatch, !t.isEmpty {
                if AXEngine.snapshotContainsText(t, in: snap) {
                    matchedDetail = snap.nodes.first(where: {
                        $0.title.localizedCaseInsensitiveContains(t) ||
                        $0.descriptionText.localizedCaseInsensitiveContains(t) ||
                        (!$0.isSecret && $0.valueText.localizedCaseInsensitiveContains(t))
                    })?.compactLine ?? t
                } else {
                    satisfied = false
                }
            }

            if satisfied, let r = refExists, !r.isEmpty {
                if !AXEngine.snapshotContainsIdentity(refExistsIdentity, refFallback: r, in: snap) {
                    satisfied = false
                }
            }

            if satisfied, let r = refGone, !r.isEmpty {
                if AXEngine.snapshotContainsIdentity(refGoneIdentity, refFallback: r, in: snap) {
                    satisfied = false
                }
            }

            if satisfied, let tc = titleContains, !tc.isEmpty {
                if !snap.windowTitle.lowercased().contains(tc.lowercased()) {
                    satisfied = false
                }
            }

            if satisfied, let reqIdle = idleMs {
                if let prev = lastIdleDiffSnap {
                    let changes = AXEngine.diff(before: prev, after: snap, cap: 5)
                    if changes.isEmpty {
                        if let since = idleSince {
                            if Date().timeIntervalSince(since) * 1000.0 >= Double(reqIdle) {
                                matchedDetail = "idle>=\(reqIdle)ms"
                            } else {
                                satisfied = false
                            }
                        } else {
                            idleSince = Date()
                            satisfied = false
                        }
                    } else {
                        idleSince = nil
                        satisfied = false
                    }
                } else {
                    satisfied = false
                }
                lastIdleDiffSnap = snap
            }

            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000.0)
            if satisfied {
                audit.record(tool: "cu_wait", windowId: scope.descriptor.windowId, bundleId: scope.descriptor.bundleId, ok: true, method: "wait", targetSummary: "elapsed=\(elapsedMs)ms", extra: ["timing_ms": Double(elapsedMs)])
                return ToolResponse(payload: [
                    "ok": true,
                    "satisfied": true,
                    "elapsed_ms": elapsedMs,
                    "epoch": newEpoch,
                    "window_title": snap.windowTitle,
                    "matched": matchedDetail as Any
                ])
            }

            if Date() >= deadline {
                return ToolResponse(payload: [
                    "ok": true,
                    "satisfied": false,
                    "elapsed_ms": elapsedMs,
                    "epoch": newEpoch,
                    "window_title": snap.windowTitle
                ])
            }

            if eventObserver.isRunning {
                _ = eventObserver.waitForNotification(since: seqBefore, timeoutMs: pollMs)
            } else {
                try? await Task.sleep(nanoseconds: UInt64(pollMs) * 1_000_000)
            }
        }
    }

    private static let finalSystemActions: Set<String> = [
        "log_out", "restart", "shut_down", "sleep_now", "erase"
    ]

    private static let knownSystemActions: Set<String> = [
        "volume_get", "volume_up", "volume_down", "volume_set", "mute_toggle",
        "dark_mode_get", "dark_mode_toggle", "dark_mode_set",
        "play_pause", "next_track", "previous_track",
        "log_out", "restart", "shut_down", "sleep_now", "erase"
    ]

    public static func runOsascriptSimple(_ script: String, timeoutSec: TimeInterval = 4.0) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        var outData = Data()
        var errData = Data()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            drainGroup.leave()
        }

        try proc.run()
        let waitRes = doneSem.wait(timeout: .now() + timeoutSec)
        if waitRes == .timedOut {
            proc.terminate()
            if doneSem.wait(timeout: .now() + 0.2) == .timedOut && proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = doneSem.wait(timeout: .now() + 0.2)
            }
            _ = drainGroup.wait(timeout: .now() + 0.5)
            throw CUError(
                .actionFailed,
                "cu_system osascript timed out after \(timeoutSec)s (a macOS Automation prompt may be waiting or System Events is unresponsive)."
            )
        }
        drainGroup.wait()
        guard proc.terminationStatus == 0 else {
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "osascript error"
            throw CUError(.actionFailed, "cu_system command failed: \(errMsg)")
        }
        return String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func postMediaKey(keyType: Int32) throws {
        // NX_KEYTYPE_PLAY = 16, NX_KEYTYPE_NEXT = 17, NX_KEYTYPE_PREVIOUS = 18
        for isDown in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: isDown ? 0x0a00 : 0x0b00)
            let data1 = Int((keyType << 16) | (isDown ? 0x0a00 : 0x0b00))
            guard let nsEvent = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ), let cgEvent = nsEvent.cgEvent else {
                throw CUError(.actionFailed, "Failed to allocate macOS media key event.")
            }
            cgEvent.setIntegerValueField(.eventSourceUserData, value: input.watchdog.sessionSyntheticTag)
            input.watchdog.markSyntheticEvent()
            cgEvent.post(tap: .cghidEventTap)
            if isDown { usleep(10_000) }
        }
    }

    private static func parseVolumeValue(_ raw: Any?) throws -> Int {
        if let str = raw as? String, let v = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)), (0...100).contains(v) {
            return v
        }
        if let num = raw as? NSNumber,
           CFGetTypeID(num) != CFBooleanGetTypeID(),
           floor(num.doubleValue) == num.doubleValue {
            let v = num.intValue
            if (0...100).contains(v) {
                return v
            }
        }
        throw CUError(.invalidParams, "volume_set requires 'value' integer (or numeric string) in 0..100.")
    }

    private static func parseDarkModeValue(_ raw: Any?) throws -> Bool {
        if let b = raw as? Bool { return b }
        if let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if str == "on" || str == "true" { return true }
            if str == "off" || str == "false" { return false }
        }
        throw CUError(.invalidParams, "dark_mode_set requires value 'on' or 'off'.")
    }

    private func handleSystem(_ args: [String: Any], timer: PhaseTimer? = nil) throws -> ToolResponse {
        try checkKillLatch(for: "cu_system")
        guard let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !action.isEmpty else {
            throw CUError(.invalidParams, "cu_system requires 'action'.")
        }
        let dryRun = (args["dry_run"] as? Bool) ?? false

        guard CUSession.knownSystemActions.contains(action) else {
            throw CUError(.invalidParams, "Unsupported cu_system action '\(action)'.")
        }

        if CUSession.finalSystemActions.contains(action) {
            if dryRun {
                return ToolResponse(payload: [
                    "ok": true,
                    "dry_run": true,
                    "action": action,
                    "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue,
                    "would_block": true,
                    "block_code": CUErrorCode.confirmRequired.rawValue
                ])
            }
            if let rawToken = (args["confirm_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawToken.isEmpty {
                _ = try approvalStore.consumeIfValid(
                    token: rawToken,
                    tool: "cu_system",
                    args: args,
                    stateBinding: "system:\(action)"
                )
                throw CUError(
                    .confirmRequired,
                    "System action '\(action)' is classified as final-tier (irreversible or ends your session) and must be performed manually by the human.",
                    details: ["action": action, "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue, "manual_only": true]
                )
            }
            let rec = try approvalStore.issuePending(
                tool: "cu_system",
                args: args,
                stateBinding: "system:\(action)",
                reason: "System action '\(action)' is final-tier.",
                preview: "cu_system(\(action))"
            )
            throw CUError(
                .confirmRequired,
                "System action '\(action)' is classified as final-tier (irreversible or ends your session) and requires explicit human approval.",
                details: [
                    "action": action,
                    "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue,
                    "approval_id": rec.approvalId,
                    "approval_expires_at": rec.expiresAt,
                    "approval_command": "tandem --cli approve \(rec.approvalId)"
                ]
            )
        }

        var validatedVolume: Int?
        var validatedDarkMode: Bool?
        if action == "volume_set" {
            validatedVolume = try CUSession.parseVolumeValue(args["value"])
        } else if action == "dark_mode_set" {
            validatedDarkMode = try CUSession.parseDarkModeValue(args["value"])
        }

        let isLook = (action == "volume_get" || action == "dark_mode_get")
        let tier: SecurityPolicy.ActionRiskTier = isLook ? .look : .change

        if dryRun {
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "action": action,
                "risk_tier": tier.rawValue
            ])
        }

        var resultText = ""
        switch action {
        case "volume_get":
            resultText = try CUSession.runOsascriptSimple("output volume of (get volume settings)")
        case "volume_up":
            resultText = try CUSession.runOsascriptSimple("set v to (output volume of (get volume settings)) + 10\nif v > 100 then set v to 100\nset volume output volume v\nreturn v")
        case "volume_down":
            resultText = try CUSession.runOsascriptSimple("set v to (output volume of (get volume settings)) - 10\nif v < 0 then set v to 0\nset volume output volume v\nreturn v")
        case "volume_set":
            let v = validatedVolume!
            resultText = try CUSession.runOsascriptSimple("set volume output volume \(v)\nreturn \(v)")
        case "mute_toggle":
            resultText = try CUSession.runOsascriptSimple("set m to output muted of (get volume settings)\nset volume output muted (not m)\nreturn (not m)")
        case "dark_mode_get":
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences to return dark mode")
        case "dark_mode_toggle":
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences\nset dark mode to not dark mode\nreturn dark mode\nend tell")
        case "dark_mode_set":
            let b = validatedDarkMode! ? "true" : "false"
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences\nset dark mode to \(b)\nreturn dark mode\nend tell")
        case "play_pause":
            try postMediaKey(keyType: 16)
            resultText = "media_play_pause_sent"
        case "next_track":
            try postMediaKey(keyType: 17)
            resultText = "media_next_sent"
        case "previous_track":
            try postMediaKey(keyType: 18)
            resultText = "media_previous_sent"
        default:
            throw CUError(.invalidParams, "Unsupported cu_system action '\(action)'.")
        }

        audit.record(tool: "cu_system", windowId: nil, bundleId: "com.apple.system", ok: true, method: action, targetSummary: tier.rawValue, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
        return ToolResponse(payload: [
            "ok": true,
            "action": action,
            "risk_tier": tier.rawValue,
            "value": resultText
        ])
    }

    private func handleGuide(_ args: [String: Any], timer: PhaseTimer? = nil) throws -> ToolResponse {
        try checkKillLatch(for: "cu_guide")
        let action = ((args["action"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let result: [String: Any]
        switch action {
        case "start":
            let steps = try GuideStep.parseList(args["steps"])
            let wait = (args["wait"] as? Bool) ?? false
            let timeoutMs = (args["timeout_ms"] as? NSNumber)?.intValue ?? 600_000
            result = guideManager.start(steps: steps, wait: wait, timeoutMs: timeoutMs)
        case "status":
            result = guideManager.status()
        case "next":
            let stepIdx = (args["step_index"] as? NSNumber)?.intValue
            result = guideManager.advance(stepIndex: stepIdx)
        case "stop":
            guideManager.stop(reason: "agent_stopped")
            result = guideManager.status()
        default:
            throw CUError(.invalidParams, "Unsupported cu_guide action '\(action)'. Use start, status, next, or stop.")
        }
        audit.record(tool: "cu_guide", windowId: nil, bundleId: "com.google.Chrome", ok: true, method: action, targetSummary: action, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
        return ToolResponse(payload: result)
    }

    private func handleScript(_ args: [String: Any], timer: PhaseTimer? = nil) throws -> ToolResponse {
        guard let code = args["code"] as? String else {
            throw CUError(.invalidParams, "cu_script requires 'code' string.")
        }
        let timeoutMs = (args["timeout_ms"] as? NSNumber)?.intValue ?? 15_000
        let maxCalls = (args["max_calls"] as? NSNumber)?.intValue ?? 64
        let resetBefore = (args["reset"] as? Bool) ?? false
        let fullTrace = (args["full_trace"] as? Bool) ?? false

        var result = try scriptEngine.execute(
            code: code,
            timeoutMs: timeoutMs,
            maxCalls: maxCalls,
            resetBefore: resetBefore,
            fullTrace: fullTrace
        )
        if let retStr = result["result"] as? String {
            let tr = OutputGuard.truncateIfNeeded(retStr, label: "script-result")
            if tr.truncated {
                result["result"] = tr.text
                result["truncated"] = true
                result["total_bytes"] = tr.totalBytes
                if let fp = tr.fullPath { result["full_output_path"] = fp }
            }
        } else if let retVal = result["result"], !(retVal is NSNull) {
            let serialized = JSONCodec.stringify(retVal)
            if serialized.utf8.count > OutputGuard.defaultMaxBytes {
                let tr = OutputGuard.truncateIfNeeded(serialized, label: "script-result")
                if tr.truncated {
                    result["result"] = tr.text
                    result["truncated"] = true
                    result["total_bytes"] = tr.totalBytes
                    if let fp = tr.fullPath { result["full_output_path"] = fp }
                }
            }
        }
        var scriptAuditExtra: [String: Any] = [:]
        if let ms = timer?.snapshot()["total"] { scriptAuditExtra["timing_ms"] = ms }
        audit.record(
            tool: "cu_script",
            windowId: scopedWindowId,
            bundleId: scopedBundleId,
            ok: true,
            method: "jsc",
            targetSummary: "calls=\(result["calls_executed"] ?? 0)",
            extra: scriptAuditExtra
        )
        return ToolResponse(payload: result)
    }

    private func handleRelease(_ args: [String: Any], timer: PhaseTimer? = nil) async throws -> ToolResponse {
        input.releaseAllHeldInputs()
        scriptEngine.reset()
        let reason = (args["reason"] as? String) ?? "session_complete"
        let closeChrome = (args["close_chrome"] as? Bool) ?? true
        let closeAppsParam = args["close_apps"] as? Bool

        let (wid, bid, wasHardKilled, pathsToDelete) = stateLock.withLock {
            (scopedWindowId, scopedBundleId, sessionReleasedByHardKill || input.watchdog.isHardKilled, sessionCapturePaths)
        }
        let deletedCount = pathsToDelete.count
        StoragePaths.deleteFiles(pathsToDelete)
        OutputGuard.SpillStore.shared.clear()

        var closedTabIds: [Int] = []
        var skippedTabs: [[String: Any]] = []
        var closedApps: [[String: Any]] = []
        var closedWindowIds: [Int] = []
        var skippedApps: [[String: Any]] = []

        if wasHardKilled {
            for t in ownedResources.allOwnedChromeTabs() {
                skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "session_hard_killed"])
            }
            for a in ownedResources.allOwnedApps() {
                skippedApps.append(["bundle_id": a.bundleId, "pid": Int(a.pid), "reason": "session_hard_killed"])
            }
        } else {
            if closeChrome {
                let allTabs = ownedResources.allOwnedChromeTabs()
                let toClose = allTabs.filter { $0.ephemeral && $0.pinnedReason == nil }
                for t in allTabs where !t.ephemeral || t.pinnedReason != nil {
                    skippedTabs.append([
                        "tab_id": t.tabId,
                        "url": t.lastAgentURL,
                        "reason": t.pinnedReason ?? "keep_open"
                    ])
                }
                if !toClose.isEmpty {
                    let batch = toClose.map {
                        (
                            tabId: $0.tabId,
                            expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                            checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: false)
                        )
                    }
                    let batchResults = chromeCleanupLock.withLock {
                        try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5)
                    }
                    if let results = batchResults {
                        for res in results {
                            switch res.status {
                            case "CLOSED", "ALREADY_CLOSED":
                                ownedResources.removeChromeTab(tabId: res.tabId)
                                journal.recordTabClosed(tabId: res.tabId)
                                closedTabIds.append(res.tabId)
                            case "SKIPPED_USER_VIEWING":
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "user_viewing")
                                journal.recordTabPinned(tabId: res.tabId, reason: "user_viewing")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "user_viewing"])
                            case "SKIPPED_USER_NAVIGATED":
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "user_navigated")
                                journal.recordTabPinned(tabId: res.tabId, reason: "user_navigated")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "user_navigated"])
                            default:
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "close_blocked")
                                journal.recordTabPinned(tabId: res.tabId, reason: "close_blocked")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "close_blocked"])
                            }
                        }
                    } else {
                        for t in toClose {
                            skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "chrome_unavailable"])
                        }
                    }
                }
            } else {
                for t in ownedResources.allOwnedChromeTabs() {
                    skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "close_chrome_false"])
                }
            }

            if closeAppsParam != false {
                let ephemeralOnly = (closeAppsParam == nil)
                let candidates = ownedResources.unpinnedApps(ephemeralOnly: ephemeralOnly)
                for rec in candidates {
                    do {
                        let res = try await closeAppSafely(
                            bundleId: rec.bundleId,
                            pid: rec.pid,
                            windowId: nil,
                            scopeMode: "auto",
                            allowUnowned: false
                        )
                        if (res["closed_app"] as? Bool) == true {
                            closedApps.append(["bundle_id": rec.bundleId, "pid": Int(rec.pid)])
                        }
                        if let wids = res["closed_window_ids"] as? [Int] {
                            closedWindowIds.append(contentsOf: wids)
                        }
                        if (res["closed_app"] as? Bool) != true && ((res["closed_window_ids"] as? [Int])?.isEmpty ?? true) {
                            skippedApps.append([
                                "bundle_id": rec.bundleId,
                                "pid": Int(rec.pid),
                                "reason": (res["reason"] as? String) ?? "kept_open"
                            ])
                        }
                    } catch let err as CUError {
                        skippedApps.append([
                            "bundle_id": rec.bundleId,
                            "pid": Int(rec.pid),
                            "reason": err.code.rawValue.lowercased(),
                            "message": err.message
                        ])
                    }
                }
            }
        }

        guideManager.stop(reason: "released")
        chromeBridge.stopHeadlessChrome()
        clearScope(markHardKilled: false)
        audit.record(tool: "cu_release", windowId: wid, bundleId: bid, ok: true, method: "release", targetSummary: reason, extra: timer.map { ["timing_ms": $0.snapshot()["total"] ?? 0] } ?? [:])
        telemetry.recordSessionSummary(reason: reason)
        telemetry.flush(timeoutSec: 1.5, includeHints: false)
        return ToolResponse(payload: [
            "ok": true,
            "released": true,
            "reason": reason,
            "deleted_captures": deletedCount,
            "closed_tab_ids": closedTabIds,
            "skipped_tabs": skippedTabs,
            "closed_apps": closedApps,
            "closed_window_ids": closedWindowIds,
            "skipped_apps": skippedApps
        ])
    }

    // MARK: - Internal Invariants & Helpers

    private func checkKillLatch(for actionName: String) throws {
        if sessionReleasedByHardKill || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
            throw CUError(
                .sessionReleased,
                "Session was released by double-Escape hard kill (\(actionName) blocked). Call cu_release or cu_scope to start a new session."
            )
        }
        try input.watchdog.checkForUserTakeover()
    }

    /// Deterministic ownership check for `cu_apps(close)` before closing windows or terminating an app.
    public static func verifyAppCloseOwnership(
        record: OwnedAppRecord?,
        windowId: CGWindowID?,
        scopeMode: String,
        allowUnowned: Bool,
        liveWindowIds: Set<CGWindowID>,
        resolvedLabel: String
    ) throws -> (targetWinIds: [CGWindowID], unownedWinIds: Set<CGWindowID>, shouldCloseWindowOnly: Bool) {
        let ownedIds = record?.ownedWindowIds ?? []
        let unownedWinIds = liveWindowIds.subtracting(ownedIds)

        if !allowUnowned {
            guard let rec = record else {
                throw CUError(
                    .outOfScope,
                    "App/window '\(resolvedLabel)' was not opened by this session. Pass allow_unowned: true to close it explicitly."
                )
            }
            if let wid = windowId {
                guard rec.ownedWindowIds.contains(wid) && !rec.preExistingWindowIds.contains(wid) else {
                    throw CUError(
                        .outOfScope,
                        "Window \(wid) of '\(resolvedLabel)' was not opened by this session. Pass allow_unowned: true to close it explicitly."
                    )
                }
            } else if scopeMode == "app" && (rec.wasAlreadyRunning || !unownedWinIds.isEmpty) {
                throw CUError(
                    .outOfScope,
                    "App '\(resolvedLabel)' was already running before this session or has user-opened windows. Use scope:'window' or pass allow_unowned: true to quit the whole app."
                )
            }
        }

        let targetWinIds: [CGWindowID] = {
            if let wid = windowId { return [wid] }
            if let rec = record { return Array(rec.ownedWindowIds).filter { liveWindowIds.contains($0) }.sorted() }
            return Array(liveWindowIds).sorted()
        }()

        let shouldCloseWindowOnly: Bool = {
            if scopeMode == "window" || windowId != nil { return true }
            if scopeMode == "app" { return false }
            if let rec = record {
                return rec.wasAlreadyRunning || !unownedWinIds.isEmpty
            }
            return false
        }()

        return (targetWinIds, unownedWinIds, shouldCloseWindowOnly)
    }

    private func closeAppSafely(
        bundleId: String?,
        pid: pid_t?,
        windowId: CGWindowID?,
        scopeMode: String,
        allowUnowned: Bool
    ) async throws -> [String: Any] {
        var record: OwnedAppRecord? = nil
        if let wid = windowId {
            record = ownedResources.ownedApp(containingWindowId: wid)
        }
        if record == nil, let pid {
            record = ownedResources.ownedApp(pid: pid)
        }
        if record == nil, let bid = bundleId, !bid.isEmpty {
            record = ownedResources.ownedApp(bundleId: bid)
        }

        var resolvedLookupPid = pid
        if resolvedLookupPid == nil, record == nil, let wid = windowId, allowUnowned {
            resolvedLookupPid = ax.listWindows(policy: policy, filterPid: nil).first(where: { $0.windowId == wid })?.pid
        }

        let targetApp: NSRunningApplication? = {
            if let pid = resolvedLookupPid {
                return NSRunningApplication(processIdentifier: pid)
            }
            if let rec = record {
                return NSRunningApplication(processIdentifier: rec.pid)
            }
            if let bid = bundleId, !bid.isEmpty {
                if bid.lowercased() == "com.google.chrome" {
                    return ChromeBridge.runningGUIChromeApps().first
                }
                return NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated })
            }
            return nil
        }()

        let resolvedBundleId = targetApp?.bundleIdentifier ?? record?.bundleId ?? bundleId ?? ""
        let resolvedName = targetApp?.localizedName ?? record?.appName ?? resolvedBundleId
        let resolvedPid = targetApp?.processIdentifier ?? record?.pid ?? resolvedLookupPid ?? 0
        let resolvedLabel = resolvedBundleId.isEmpty ? "pid=\(resolvedPid)" : resolvedBundleId
        let exePath = resolvedPid > 0 ? SecurityPolicy.executablePath(for: resolvedPid) : nil

        if !resolvedBundleId.isEmpty || exePath != nil {
            if case .failure(let err) = policy.authorizeApp(
                pid: resolvedPid,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                executablePath: exePath,
                checkAncestry: resolvedPid > 0
            ) {
                throw err
            }
        }

        let preCheck = try Self.verifyAppCloseOwnership(
            record: record,
            windowId: windowId,
            scopeMode: scopeMode,
            allowUnowned: allowUnowned,
            liveWindowIds: record?.ownedWindowIds ?? [],
            resolvedLabel: resolvedLabel
        )
        _ = preCheck

        guard let app = targetApp, !app.isTerminated else {
            if let rec = record {
                ownedResources.removeApp(pid: rec.pid)
            }
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "closed_app": false,
                "closed_window_ids": [] as [Int],
                "reason": "already_terminated"
            ]
        }

        if let rec = record, let recDate = rec.launchDate, let curDate = app.launchDate, abs(recDate.timeIntervalSince(curDate)) > 1.0 {
            ownedResources.removeApp(pid: rec.pid)
            throw CUError(.outOfScope, "Tracked PID \(app.processIdentifier) was recycled by another process; refusing to terminate.")
        }

        let allLiveWinIds = ax.allWindowIds(forPid: app.processIdentifier)
        let axWins = ax.axWindowsById(forPid: app.processIdentifier)
        let plan = try Self.verifyAppCloseOwnership(
            record: record,
            windowId: windowId,
            scopeMode: scopeMode,
            allowUnowned: allowUnowned,
            liveWindowIds: allLiveWinIds,
            resolvedLabel: resolvedLabel
        )
        let targetWinIds = plan.targetWinIds
        let unownedWinIds = plan.unownedWinIds
        let shouldCloseWindowOnly = plan.shouldCloseWindowOnly

        // Unsaved work / open sheet guard across all target windows
        for wid in targetWinIds {
            if let winEl = axWins[wid] {
                if ax.isWindowDocumentEdited(winEl) || ax.findOpenSheet(in: winEl) != nil {
                    ownedResources.pinAll(reason: "unsaved_changes")
                    throw CUError(
                        .confirmRequired,
                        "Window \(wid) of '\(resolvedName)' has unsaved changes or an open sheet; refusing to close.",
                        details: ["window_id": Int(wid), "bundle_id": resolvedBundleId]
                    )
                }
            }
        }

        if shouldCloseWindowOnly {
            var closedWids: [Int] = []
            for wid in targetWinIds {
                guard let winEl = axWins[wid] else { continue }
                if ax.closeWindowGracefully(winEl) {
                    // Poll briefly (up to 300ms) for a newly popped Save confirmation sheet
                    let sheetDeadline = Date().addingTimeInterval(0.30)
                    var poppedSheet = false
                    while Date() < sheetDeadline {
                        if ax.findOpenSheet(in: winEl) != nil {
                            poppedSheet = true
                            break
                        }
                        if !ax.allWindowIds(forPid: app.processIdentifier).contains(wid) {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if poppedSheet {
                        ownedResources.pinAll(reason: "unsaved_changes")
                        throw CUError(.needsHuman, "Closing window \(wid) of '\(resolvedName)' opened a Save/confirmation sheet; paused for human.")
                    }
                    closedWids.append(Int(wid))
                    ownedResources.removeOwnedWindow(pid: app.processIdentifier, windowId: wid)
                    if scopedWindowId == wid {
                        clearScope(markHardKilled: false)
                    }
                }
            }
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "pid": Int(app.processIdentifier),
                "closed_app": false,
                "closed_window_ids": closedWids,
                "reason": !unownedWinIds.isEmpty ? "kept_app_user_windows" : (record?.wasAlreadyRunning == true ? "kept_preexisting_app" : "window_closed")
            ]
        }

        // App-level graceful termination: check ALL live windows for dirty state first!
        for (wid, winEl) in axWins {
            if ax.isWindowDocumentEdited(winEl) || ax.findOpenSheet(in: winEl) != nil {
                ownedResources.pinAll(reason: "unsaved_changes")
                throw CUError(
                    .confirmRequired,
                    "Window \(wid) of '\(resolvedName)' has unsaved changes or an open sheet; refusing to quit.",
                    details: ["window_id": Int(wid), "bundle_id": resolvedBundleId]
                )
            }
        }
        if record != nil && !unownedWinIds.isEmpty && scopeMode == "auto" {
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "pid": Int(app.processIdentifier),
                "closed_app": false,
                "closed_window_ids": [] as [Int],
                "reason": "user_opened_window"
            ]
        }

        _ = app.terminate()
        let termDeadline = Date().addingTimeInterval(1.0)
        while Date() < termDeadline {
            if app.isTerminated {
                ownedResources.removeApp(pid: app.processIdentifier)
                if scopedPid == app.processIdentifier {
                    clearScope(markHardKilled: false)
                }
                return [
                    "ok": true,
                    "action": "close",
                    "bundle_id": resolvedBundleId,
                    "pid": Int(app.processIdentifier),
                    "closed_app": true,
                    "closed_window_ids": targetWinIds.map { Int($0) },
                    "reason": "terminated"
                ]
            }
            for (_, winEl) in ax.axWindowsById(forPid: app.processIdentifier) {
                if ax.findOpenSheet(in: winEl) != nil {
                    ownedResources.pinAll(reason: "unsaved_changes")
                    throw CUError(.needsHuman, "Quitting '\(resolvedName)' opened a Save/confirmation sheet; paused for human.")
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        throw CUError(.needsHuman, "'\(resolvedName)' did not terminate within 1.0s (it may have unsaved state or a confirmation dialog).")
    }

    private func currentEpoch() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return epoch
    }

    @discardableResult
    private func bumpEpoch() -> Int {
        stateLock.lock()
        epoch += 1
        let val = epoch
        stateLock.unlock()
        return val
    }

    private func trackAndEnableEnhancedUI(pid: pid_t) {
        let appEl = AXUIElementCreateApplication(pid)
        stateLock.lock()
        let needsRead = (originalAXFlagsByPid[pid] == nil)
        stateLock.unlock()
        if needsRead {
            let enh = ax.boolAttribute(pid, attr: "AXEnhancedUserInterface")
            let man = ax.boolAttribute(pid, attr: "AXManualAccessibility")
            stateLock.lock()
            if originalAXFlagsByPid[pid] == nil {
                originalAXFlagsByPid[pid] = (enhanced: enh, manual: man)
            }
            stateLock.unlock()
        }
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private func restoreEnhancedUI(excludingPid: pid_t? = nil) {
        stateLock.lock()
        let toRestore = originalAXFlagsByPid.filter { $0.key != excludingPid }
        if let excludingPid {
            originalAXFlagsByPid = originalAXFlagsByPid.filter { $0.key == excludingPid }
        } else {
            originalAXFlagsByPid.removeAll()
        }
        stateLock.unlock()

        for (pid, orig) in toRestore {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, orig.enhanced ? kCFBooleanTrue : kCFBooleanFalse)
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, orig.manual ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }

    private func requireForegroundAccess(for actionName: String) throws {
        if scopedBackground {
            throw CUError(
                .invalidParams,
                "\(actionName) requires foreground focus and is blocked in background: true mode. Re-scope with background: false, or use AX/cu_chrome background actions."
            )
        }
        try foregroundLock.acquire()
    }

    private func recordScreenSecrets(from snap: AXSnapshot) {
        let combined = snap.nodes
            .filter { ($0.role == "AXStaticText" || $0.role == "AXHeading") && !$0.isSecret }
            .map { $0.valueText.isEmpty ? $0.bestLabel : $0.valueText }
            .joined(separator: " ")
        if !combined.isEmpty {
            recordScreenSecrets(from: combined)
        }
    }

    private func recordScreenSecrets(from text: String, replace: Bool = false) {
        let extracted = SecurityPolicy.extractScreenSecrets(from: text)
        stateLock.lock()
        if replace {
            recentScreenSecrets.removeAll()
        }
        for tok in extracted where recentScreenSecrets.count < 32 {
            recentScreenSecrets.insert(tok)
        }
        stateLock.unlock()
    }

    private func snapshotScreenSecrets() -> Set<String> {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recentScreenSecrets
    }

    public static func originOfURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty,
              let comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        if let port = comps.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public func recordPromptInjectionTaint(origin: String?, signals: [String]) {
        guard !signals.isEmpty else { return }
        stateLock.lock()
        taintDetectedInjection = true
        if let origin, !origin.isEmpty {
            taintOrigin = origin
        }
        var merged = Set(taintSignals)
        for s in signals { merged.insert(s) }
        taintSignals = merged.sorted()
        stateLock.unlock()
    }

    public func snapshotTaintState() -> (detected: Bool, origin: String?, signals: [String]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (taintDetectedInjection, taintOrigin, taintSignals)
    }

    public func clearTaintState() {
        stateLock.lock()
        taintDetectedInjection = false
        taintOrigin = nil
        taintSignals.removeAll()
        stateLock.unlock()
    }

    private func clearScope(markHardKilled: Bool = false) {
        input.releaseAllHeldInputs()
        foregroundLock.release()
        if let lt = leaseTable {
            lt.releaseAll(clientId: clientId)
        }
        capture.stopWarmStream()
        eventObserver.stop()
        stateLock.lock()
        scopedWindowId = nil
        scopedPid = nil
        scopedBundleId = nil
        scopedAppName = nil
        scopedAXWindow = nil
        scopedBackground = false
        scopedWebOnly = false
        sessionReadOnly = false
        lastSnapshot = nil
        lastSnapshotId = nil
        lastSnapshotTime = 0
        lastSnapshotObserverSeq = 0
        lastSnapshotOptionsKey = ""
        lastSnapshotBounds = nil
        retainedSnapshots.clear()
        imageTransforms.removeAll()
        sessionCapturePaths.removeAll()
        recentScreenSecrets.removeAll()
        taintDetectedInjection = false
        taintOrigin = nil
        taintSignals.removeAll()
        watchdogTripped = false
        sessionReleasedByHardKill = markHardKilled
        stateLock.unlock()
        restoreEnhancedUI()
        input.watchdog.reset(preserveHardKill: markHardKilled)
    }

    private func requireActiveScope() throws -> (descriptor: WindowDescriptor, axWindow: AXUIElement) {
        if sessionReleasedByHardKill || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
            throw CUError(.sessionReleased, "Session was released by double-Escape hard kill. Call cu_release or cu_scope to start a new session.")
        }
        if watchdogTripped {
            throw CUError(.userTookOver, "Session paused after human takeover. Call cu_scope to resume.")
        }
        guard let wid = scopedWindowId, let pid = scopedPid, let axWin = scopedAXWindow else {
            throw CUError(.outOfScope, "No window is currently scoped. Call cu_apps(action:'list') then cu_scope first.")
        }
        do {
            let desc = try ax.refreshWindowDescriptor(windowId: wid, pid: pid, axWindow: axWin, policy: policy)
            input.watchdog.updateScopedFrame(desc.frame)
            if let sensitive = SecurityPolicy.sensitiveWindowReason(title: desc.title, url: lastSnapshot?.urlHint) {
                throw CUError(.needsHuman, sensitive, details: ["window_id": Int(desc.windowId)])
            }
            return (desc, axWin)
        } catch let err as CUError where err.code == .outOfScope {
            clearScope()
            throw err
        }
    }

    private func ensureSnapshot(for scope: (descriptor: WindowDescriptor, axWindow: AXUIElement), includeMenus: Bool = false) -> AXSnapshot {
        if let snap = lastSnapshot, snap.windowId == scope.descriptor.windowId {
            let hasMenus = !includeMenus || snap.nodes.contains(where: { $0.pathTag.hasPrefix("menu") || $0.role == "AXMenuBarItem" || $0.role == "AXMenuItem" })
            if hasMenus {
                return snap
            }
        }
        let newEpoch = bumpEpoch()
        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        let snap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: newEpoch,
            maxNodes: 200,
            webOnly: scopedWebOnly,
            isBrowser: isBrowser,
            includeMenus: includeMenus
        )
        recordScreenSecrets(from: snap)
        lastSnapshot = snap
        return snap
    }

    private func resolveRef(_ ref: String, in snap: AXSnapshot) throws -> (node: AXNodeInfo, el: AXUIElement) {
        guard let el = snap.elementsByRef[ref], let node = snap.nodes.first(where: { $0.ref == ref }) else {
            throw CUError(.staleRef, "Unknown or stale ref '\(ref)' at epoch \(snap.epoch). Run cu_observe(mode:'ax') to refresh refs.")
        }
        guard ax.isElementAlive(el) else {
            throw CUError(.staleRef, "Target element '\(ref)' from epoch \(snap.epoch) is no longer live. Run cu_observe(mode:'ax') to refresh refs.")
        }
        return (node, el)
    }

    /// Public deterministic check used by tests and pointer input paths to detect live resizes or Stage Manager scaling.
    public static func validateWindowGeometry(
        expectedFrame: GlobalRect,
        liveAXFrame: GlobalRect?,
        liveServerFrame: GlobalRect?,
        sizeTolerance: Double = 4.0,
        serverTolerance: Double = 6.0
    ) throws {
        if let axF = liveAXFrame, expectedFrame.width > 0, expectedFrame.height > 0 {
            if abs(axF.width - expectedFrame.width) > sizeTolerance ||
                abs(axF.height - expectedFrame.height) > sizeTolerance {
                throw CUError(
                    .windowChanged,
                    "Window size changed from \(Int(expectedFrame.width))x\(Int(expectedFrame.height)) to \(Int(axF.width))x\(Int(axF.height)). Observe fresh state before pointer input."
                )
            }
        }
        if let axF = liveAXFrame, let srvF = liveServerFrame, axF.width > 0, axF.height > 0, srvF.width > 0, srvF.height > 0 {
            if abs(axF.width - srvF.width) > serverTolerance ||
                abs(axF.height - srvF.height) > serverTolerance {
                throw CUError(
                    .windowChanged,
                    "Window AX frame (\(Int(axF.width))x\(Int(axF.height))) disagrees with WindowServer bounds (\(Int(srvF.width))x\(Int(srvF.height))) (e.g. Stage Manager transform). Observe fresh state or use semantic AX actions."
                )
            }
        }
    }

    /// Translate a snapshot-space point by any pure window-origin shift between `snapshotWindowFrame` and `liveWindowFrame`.
    public static func translatedPoint(
        _ point: GlobalPoint,
        snapshotWindowFrame: GlobalRect,
        liveWindowFrame: GlobalRect?
    ) -> GlobalPoint {
        guard let live = liveWindowFrame,
              snapshotWindowFrame.width > 0, snapshotWindowFrame.height > 0,
              live.width > 0, live.height > 0 else {
            return point
        }
        return GlobalPoint(
            x: point.x + (live.x - snapshotWindowFrame.x),
            y: point.y + (live.y - snapshotWindowFrame.y)
        )
    }

    @discardableResult
    private func verifyWindowGeometryUnchanged(
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: AXSnapshot
    ) throws -> GlobalRect? {
        let liveAX = ax.copyFrame(scope.axWindow)
        let liveSrv = ax.liveWindowServerBounds(scope.descriptor.windowId)
        try CUSession.validateWindowGeometry(
            expectedFrame: beforeSnap.windowFrame,
            liveAXFrame: liveAX,
            liveServerFrame: liveSrv
        )
        return liveAX
    }

    /// Map normalized 0..999 thousandths of window bounds to a GlobalPoint without requiring a screenshot image_id.
    public static func resolveRelativePoint(
        rx: Double,
        ry: Double,
        windowFrame: GlobalRect
    ) throws -> GlobalPoint {
        guard windowFrame.width > 0, windowFrame.height > 0 else {
            throw CUError(.outOfBounds, "Scoped window has zero bounds; cannot resolve relative coordinates.")
        }
        guard rx >= 0, rx <= 999, ry >= 0, ry <= 999 else {
            throw CUError(.outOfBounds, "Relative coordinates must be in 0..999 thousandths (got x=\(rx), y=\(ry)).")
        }
        return GlobalPoint(
            x: windowFrame.x + (rx / 1000.0) * windowFrame.width,
            y: windowFrame.y + (ry / 1000.0) * windowFrame.height
        )
    }

    private func resolvePixelTarget(
        args: [String: Any],
        prefix: String,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        windowFrameOverride: GlobalRect? = nil
    ) throws -> GlobalPoint {
        let effectiveFrame = windowFrameOverride ?? scope.descriptor.frame
        if ((args["relative"] as? Bool) == true),
           let xNum = args["\(prefix)x"] as? NSNumber,
           let yNum = args["\(prefix)y"] as? NSNumber {
            return try CUSession.resolveRelativePoint(
                rx: xNum.doubleValue,
                ry: yNum.doubleValue,
                windowFrame: effectiveFrame
            )
        }
        guard let imageId = args["\(prefix)image_id"] as? String,
              let xNum = args["\(prefix)x"] as? NSNumber,
              let yNum = args["\(prefix)y"] as? NSNumber else {
            throw CUError(.invalidParams, "Provide either '\(prefix)ref', ('\(prefix)x', '\(prefix)y', relative:true), or ('\(prefix)image_id', '\(prefix)x', '\(prefix)y').")
        }
        guard let transform = imageTransforms[imageId] else {
            throw CUError(.staleImage, "Unknown or expired image_id '\(imageId)'. Run cu_observe(mode:'image') first.")
        }
        let imgPt = CoordinateSpace.imagePoint(x: xNum.doubleValue, y: yNum.doubleValue)
        return try transform.toGlobal(
            imgPt,
            currentWindowId: scope.descriptor.windowId,
            currentWindowFrame: scope.descriptor.frame,
            currentEpoch: currentEpoch()
        )
    }

    private func validatePointInWindow(_ pt: GlobalPoint, windowFrame: GlobalRect) throws {
        guard windowFrame.contains(pt, tolerance: 1.5) else {
            throw CUError(
                .outOfBounds,
                "Target point (\(Int(pt.x)), \(Int(pt.y))) lies outside scoped window frame \(windowFrame.toArray())."
            )
        }
        guard DisplayGeometry.isPointOnAnyDisplay(pt) else {
            throw CUError(
                .outOfBounds,
                "Target point (\(Int(pt.x)), \(Int(pt.y))) is outside active display bounds."
            )
        }
    }

    private func parseStrictInt(_ raw: Any?) throws -> Int? {
        guard let raw else { return nil }
        guard let num = raw as? NSNumber else {
            throw CUError(.invalidParams, "Expected integer parameter.")
        }
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw CUError(.invalidParams, "Boolean is not valid where integer was expected.")
        }
        return num.intValue
    }

    private func resolveChromeProcess() -> (pid: pid_t, appName: String)? {
        if let app = ChromeBridge.runningGUIChromeApps().first {
            return (app.processIdentifier, app.localizedName ?? "Google Chrome")
        }
        if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in list {
                let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
                guard owner == "Google Chrome",
                      let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else { continue }
                let pid = pid_t(pidNum.int32Value)
                guard !ChromeBridge.isHeadlessChromeProcess(pid: pid) else { continue }
                let app = NSRunningApplication(processIdentifier: pid)
                if app == nil || (app?.bundleIdentifier == "com.google.Chrome" && app?.isTerminated == false) {
                    return (pid, app?.localizedName ?? "Google Chrome")
                }
            }
        }
        return nil
    }

    /// Track consecutive unbatched `type_index`/`eval` calls on the same tab and return a runtime optimization hint when warranted.
    public func recordChromeOptimizationStreak(action: String, tabId: Int?, inScript: Bool = false) -> String? {
        if inScript {
            return nil
        }
        return stateLock.withLock {
            if action == "type_index" {
                lastEvalTabId = nil
                consecEvalCount = 0
                if let tabId, lastTypeIndexTabId == tabId {
                    consecTypeIndexCount += 1
                } else {
                    lastTypeIndexTabId = tabId
                    consecTypeIndexCount = 1
                }
                if consecTypeIndexCount >= 2 {
                    return "Batch multiple fields on the same tab with cu_chrome(action:'fill_fields', fields:[{index,text}]) to avoid repeated OSA roundtrips."
                }
                return nil
            } else if action == "eval" {
                lastTypeIndexTabId = nil
                consecTypeIndexCount = 0
                if let tabId, lastEvalTabId == tabId {
                    consecEvalCount += 1
                } else {
                    lastEvalTabId = tabId
                    consecEvalCount = 1
                }
                if consecEvalCount >= 3 {
                    return "Detected \(consecEvalCount) consecutive cu_chrome.eval calls on this tab. Batch multi-step click -> wait -> inspect flows into one cu_script call (with cu.sleep or cu.chromeWait) to avoid ~5-8s/turn LLM waits."
                }
                return nil
            } else {
                lastTypeIndexTabId = nil
                consecTypeIndexCount = 0
                lastEvalTabId = nil
                consecEvalCount = 0
                return nil
            }
        }
    }

    private func handleChrome(_ args: [String: Any], timer: PhaseTimer? = nil, inScript: Bool = false) throws -> ToolResponse {
        let action = ((args["action"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let readOnly = ((args["read_only"] as? Bool) == true) || stateLock.withLock { sessionReadOnly } || Self.isReadOnlyEnvEnabled
        try Self.validateReadOnlyChromeAction(action, readOnly: readOnly)

        try checkKillLatch(for: "cu_chrome")
        input.watchdog.armKillOnly()
        let wIdx = try parseStrictInt(args["window_index"])
        let tIdx = try parseStrictInt(args["tab_index"])
        let explicitTabId = try parseStrictInt(args["tab_id"])
        let chromeWinIdParam = try parseStrictInt(args["chrome_window_id"])
        let expectedUrlContains = args["expected_url_contains"] as? String
        if let wIdx, wIdx < 1 {
            throw CUError(.invalidParams, "cu_chrome window_index must be >= 1 (got \(wIdx)).")
        }
        if let tIdx, tIdx < 1 {
            throw CUError(.invalidParams, "cu_chrome tab_index must be >= 1 (got \(tIdx)).")
        }
        if let explicitTabId, explicitTabId < 1 {
            throw CUError(.invalidParams, "cu_chrome tab_id must be >= 1 (got \(explicitTabId)).")
        }
        if let chromeWinIdParam, chromeWinIdParam < 1 {
            throw CUError(.invalidParams, "cu_chrome chrome_window_id must be >= 1 (got \(chromeWinIdParam)).")
        }

        // Allow Chrome actions carrying tab_id (or tabs/send_to_back/close_tab/close_window/headless_scrape/network_*) even while scoped to another app so agents don't call cu_release mid-job.
        let carriesExplicitTarget = explicitTabId != nil || chromeWinIdParam != nil || ["tabs", "send_to_back", "close_tab", "close_window", "headless_scrape", "network_responses", "network_body"].contains(action)
        if !carriesExplicitTarget, let activeBundle = scopedBundleId, activeBundle.lowercased() != "com.google.chrome" {
            throw CUError(.outOfScope, "Session is scoped to '\(activeBundle)'. Pass tab_id explicitly or release scope before targeting default Chrome tabs.")
        }

        // Default to most recent owned tab for mutating/inspecting actions if no tab_id/window_index/tab_index was passed, avoiding user active-tab hijacks.
        let tabTargetedActions: Set<String> = ["navigate", "dom_snapshot", "extract_page", "eval", "upload_file", "click_index", "type_index", "fill_fields", "webmcp_list", "webmcp_call", "audit_layout"]
        let tabId: Int? = {
            if let explicitTabId { return explicitTabId }
            if wIdx == nil && tIdx == nil && tabTargetedActions.contains(action) {
                return ownedResources.mostRecentOwnedTabId()
            }
            return nil
        }()

        let sendToBack = (args["send_to_back"] as? Bool) ?? false
        let bg: Bool = {
            if let b = args["background"] as? Bool { return b }
            if action == "new_tab" || action == "new_window" || action == "send_to_back" { return true }
            if action == "focus_tab" { return scopedBackground }
            return false
        }()
        let isForegroundChrome = (action == "focus_tab" || action == "new_tab" || action == "new_window") && !bg
        let hadForegroundScope = (scopedWindowId != nil && !scopedBackground)
        if isForegroundChrome {
            try requireForegroundAccess(for: "cu_chrome(\(action), background: false)")
        }
        defer {
            if isForegroundChrome && !hadForegroundScope && scopedWindowId == nil {
                foregroundLock.release()
            }
        }

        if action != "headless_scrape" {
            chromeBridge.reapOrphanHeadlessChromeIfMultipleRunning()
        }
        let chromeProc = resolveChromeProcess()
        var modalSheetTitle: String? = nil
        if action == "headless_scrape" {
            // Isolated --headless=new worker does not touch the user's running Chrome or modal sheets.
        } else if let proc = chromeProc {
            let exePath = SecurityPolicy.executablePath(for: proc.pid)
            if case .failure(let err) = policy.authorizeApp(
                pid: proc.pid,
                bundleId: "com.google.Chrome",
                appName: proc.appName,
                executablePath: exePath,
                checkAncestry: true
            ) {
                throw err
            }
            let modalT0 = CFAbsoluteTimeGetCurrent()
            modalSheetTitle = ChromeBridge.detectOpenModalSheet(chromePid: proc.pid)
            timer?.record("modal_check", durationMs: (CFAbsoluteTimeGetCurrent() - modalT0) * 1000.0)
            if action != "tabs", let sheetTitle = modalSheetTitle {
                var sheetDetails: [String: Any] = ["sheet_title": sheetTitle]
                let chromeWins = ax.listWindows(policy: policy, filterPid: proc.pid)
                let sheetWin = chromeWins.first { desc in
                    if let resolved = try? ax.resolveWindow(windowId: desc.windowId, bundleId: nil, policy: policy),
                       ax.findOpenSheet(in: resolved.axWindow) != nil {
                        return true
                    }
                    return false
                }
                if let cgId = sheetWin?.windowId ?? chromeWins.first?.windowId {
                    sheetDetails["cg_window_id"] = Int(cgId)
                }
                throw CUError(
                    .modalSheetOpen,
                    "Google Chrome has an open macOS modal sheet ('\(sheetTitle)') which blocks Apple Events. Wait or ask the human if this dialog belongs to them, or call cu_file_pick(path) / cu_observe(web_only: false) first.",
                    details: sheetDetails
                )
            }
        } else if action == "tabs" {
            // Allow read-only CDP discovery even if NSRunningApplication did not register Chrome cleanly.
            let cdpOut = try chromeBridge.tabs()
            audit.record(tool: "cu_chrome", windowId: scopedWindowId, bundleId: "com.google.Chrome", ok: true, method: action, targetSummary: action, extra: timer.map { ["timing_ms": (($0.snapshot()["total"] ?? 0) * 100.0).rounded() / 100.0] } ?? [:])
            return ToolResponse(payload: cdpOut)
        } else if action == "network_responses" || action == "network_body" {
            // Allow CDP network inspection even without NSRunningApplication registration.
        } else if action == "new_tab" || action == "new_window" {
            // Verify policy before letting ChromeBridge.ensureChromeLaunched(background:) start Chrome.
            if case .failure(let err) = policy.authorizeApp(
                pid: 0,
                bundleId: "com.google.Chrome",
                appName: "Google Chrome",
                executablePath: nil,
                checkAncestry: false
            ) {
                throw err
            }
        } else {
            throw CUError(.outOfScope, "Google Chrome is not running. Start Chrome (or launch via cu_apps) before using cu_chrome.")
        }

        if isForegroundChrome {
            input.watchdog.beginExecutionWindow()
        }
        defer {
            if isForegroundChrome {
                input.watchdog.endExecutionWindow()
            }
        }

        let keepOpenParam = args["keep_open"] as? Bool
        let ephemeral = (args["ephemeral"] as? Bool) ?? (keepOpenParam.map { !$0 } ?? true)
        let closeAfter = (args["close_after"] as? Bool) ?? false
        let allowUnowned = (args["allow_unowned"] as? Bool) ?? false
        let forceClose = (args["force"] as? Bool) ?? false

        let inFlightTid: Int? = (tabTargetedActions.contains(action) ? tabId : nil)
        if let inFlightTid {
            ownedResources.beginChromeTabWork(tabId: inFlightTid)
        } else if let explicitTabId, (action == "focus_tab" || action == "close_tab"), ownedResources.isChromeTabOwned(explicitTabId) {
            ownedResources.touchChromeTab(tabId: explicitTabId)
        }
        defer {
            if let inFlightTid {
                ownedResources.endChromeTabWork(tabId: inFlightTid)
            }
        }

        let expectedDomHash = args["expected_dom_hash"] as? String
        let expectSpec = try ChromeBridge.ChromeExpectSpec.parse(args["expect"])
        let trackPopups = (args["track_popups"] as? Bool) ?? false
        let actionSeq: Int? = ["navigate", "click_index", "type_index", "fill_fields", "eval", "webmcp_call"].contains(action)
            ? chromeBridge.cdpClient.beginAction(action)
            : nil
        var beforePopupTabIds: Set<Int>?
        if trackPopups && (action == "click_index" || action == "eval") {
            if let snap = try? chromeBridge.tabs(), let wins = snap["windows"] as? [[String: Any]] {
                var ids = Set<Int>()
                for w in wins {
                    if let ts = w["tabs"] as? [[String: Any]] {
                        for t in ts {
                            if let tid = t["tab_id"] as? Int { ids.insert(tid) }
                        }
                    }
                }
                beforePopupTabIds = ids
            }
        }

        let resolvedLeaseTabId: Int? = {
            if let lt = leaseTable, Self.mutatingChromeActions.contains(action), action != "new_tab", action != "new_window", action != "close_window" {
                _ = lt
                if let tabId { return tabId }
                if wIdx != nil || tIdx != nil {
                    return try? chromeBridge.resolveTabId(windowIndex: wIdx, tabIndex: tIdx)
                }
            }
            return nil
        }()
        if let lt = leaseTable, let targetTid = resolvedLeaseTabId {
            try lt.acquireTab(targetTid, clientId: clientId)
        }

        chromeBridge.resetOsaExecMs()
        let preActionTuckActions: Set<String> = ["navigate", "eval", "dom_snapshot", "extract_page", "click_index", "type_index", "fill_fields", "upload_file", "focus_tab"]
        var preActionTuckResult: [String: Any]? = nil
        if sendToBack && preActionTuckActions.contains(action) && (action != "focus_tab" || bg) {
            preActionTuckResult = try? chromeBridge.sendWindowToBack(
                chromeWindowId: chromeWinIdParam,
                tabId: tabId,
                windowIndex: wIdx,
                fallbackPromoteApp: chromeProc.map { proc in { self.ax.sendWindowToBack(targetPid: proc.pid, targetWindowId: nil, policy: self.policy) } }
            )
        }
        defer {
            let osaMs = chromeBridge.consumeOsaExecMs()
            if osaMs > 0 {
                timer?.record("osa_exec", durationMs: osaMs)
            }
        }
        var out: [String: Any]
        switch action {
        case "tabs":
            out = try chromeBridge.tabs()
            if let proc = chromeProc,
               var winItems = out["windows"] as? [[String: Any]] {
                let cgWins = ax.listWindows(policy: policy, filterPid: proc.pid).map { ($0.windowId, $0.frame) }
                let chromeWins: [(chromeWindowId: Int, bounds: GlobalRect?)] = winItems.compactMap { entry in
                    guard let cwId = entry["chrome_window_id"] as? Int else { return nil }
                    var rect: GlobalRect?
                    if let arr = entry["bounds"] as? [Any], arr.count == 4 {
                        let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
                        if nums.count == 4 {
                            rect = GlobalRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                        }
                    }
                    return (cwId, rect)
                }
                let mapping = ChromeBridge.matchChromeWindowsToCGWindows(chromeWindows: chromeWins, cgWindows: cgWins)
                if !mapping.isEmpty {
                    for i in winItems.indices {
                        if let cwId = winItems[i]["chrome_window_id"] as? Int, let cgId = mapping[cwId] {
                            winItems[i]["cg_window_id"] = Int(cgId)
                        }
                    }
                    out["windows"] = winItems
                    if var tabItems = out["tabs"] as? [[String: Any]] {
                        for i in tabItems.indices {
                            if let cwId = tabItems[i]["chrome_window_id"] as? Int, let cgId = mapping[cwId] {
                                tabItems[i]["cg_window_id"] = Int(cgId)
                            }
                        }
                        out["tabs"] = tabItems
                    }
                }
            }
            if let sheetTitle = modalSheetTitle {
                out["modal_sheet_open"] = sheetTitle
            }
        case "focus_tab":
            let urlContains = args["url_contains"] as? String
            out = try chromeBridge.focusTab(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, urlContains: urlContains, background: bg)
            if let tid = out["tab_id"] as? Int, ownedResources.isChromeTabOwned(tid) {
                ownedResources.touchChromeTab(tabId: tid, url: out["url"] as? String, markForeground: !bg)
            }
        case "new_tab":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'new_tab') requires url.")
            }
            if let exfil = SecurityPolicy.detectURLExfiltration(url: url, screenSecrets: snapshotScreenSecrets()) {
                throw CUError(.needsHuman, exfil)
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            let prefWin = (wIdx == nil && bg) ? ownedResources.preferredOwnedChromeWindowId() : nil
            out = try chromeBridge.newTab(url: url, windowIndex: wIdx, background: bg, waitReady: waitReady, timeoutMs: timeoutMs, preferredWindowId: prefWin)
            if let tid = out["tab_id"] as? Int {
                try? leaseTable?.acquireTab(tid, clientId: clientId)
                ownedResources.recordChromeTab(
                    tabId: tid,
                    chromeWindowId: out["chrome_window_id"] as? Int,
                    createdWindow: (out["created_window"] as? Bool) ?? false,
                    initialURL: (out["url"] as? String) ?? url,
                    ephemeral: ephemeral,
                    openedInForeground: !bg
                )
                if let entry = ownedResources.ownedChromeTab(tid) {
                    journal.recordTabOpened(entry)
                }
            }
            out["owned"] = true
            out["ephemeral"] = ephemeral
        case "new_window":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'new_window') requires url.")
            }
            if let exfil = SecurityPolicy.detectURLExfiltration(url: url, screenSecrets: snapshotScreenSecrets()) {
                throw CUError(.needsHuman, exfil)
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            let preCgIds = chromeProc.map { ax.allWindowIds(forPid: $0.pid, minDimension: 50) } ?? Set<CGWindowID>()
            out = try chromeBridge.newWindow(url: url, background: bg, waitReady: waitReady, timeoutMs: timeoutMs)
            if let proc = chromeProc ?? resolveChromeProcess() {
                var newIds = ax.allWindowIds(forPid: proc.pid, minDimension: 50).subtracting(preCgIds)
                var attempts = 0
                while newIds.isEmpty && attempts < 6 {
                    Thread.sleep(forTimeInterval: 0.05)
                    newIds = ax.allWindowIds(forPid: proc.pid, minDimension: 50).subtracting(preCgIds)
                    attempts += 1
                }
                if !newIds.isEmpty {
                    let visibleMatch = ax.listWindows(policy: policy, filterPid: proc.pid)
                        .first(where: { newIds.contains($0.windowId) })?.windowId
                    if let cgId = visibleMatch ?? newIds.sorted().first {
                        out["cg_window_id"] = Int(cgId)
                    }
                }
            }
            if let tid = out["tab_id"] as? Int {
                try? leaseTable?.acquireTab(tid, clientId: clientId)
                ownedResources.recordChromeTab(
                    tabId: tid,
                    chromeWindowId: out["chrome_window_id"] as? Int,
                    createdWindow: true,
                    initialURL: (out["url"] as? String) ?? url,
                    ephemeral: ephemeral,
                    openedInForeground: !bg
                )
                if let entry = ownedResources.ownedChromeTab(tid) {
                    journal.recordTabOpened(entry)
                }
            }
            out["owned"] = true
            out["ephemeral"] = ephemeral
        case "navigate":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'navigate') requires url.")
            }
            if let exfil = SecurityPolicy.detectURLExfiltration(url: url, screenSecrets: snapshotScreenSecrets()) {
                throw CUError(.needsHuman, exfil)
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            out = try chromeBridge.navigate(url: url, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, waitReady: waitReady, timeoutMs: timeoutMs)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "dom_snapshot":
            let maxEls = try parseStrictInt(args["max_elements"]) ?? 120
            let compact = (args["compact"] as? Bool) ?? false
            let delta = (args["delta"] as? Bool) ?? false
            let query = args["query"] as? String
            out = try chromeBridge.domSnapshot(maxElements: maxEls, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, compact: compact, delta: delta, query: query)
            var scanParts: [String] = []
            if let title = out["title"] as? String { scanParts.append(title) }
            if let els = out["elements"] as? [[String: Any]] {
                for el in els {
                    if let l = el["label"] as? String { scanParts.append(l) }
                    if let v = el["value"] as? String, v != "<REDACTED>" { scanParts.append(v) }
                    if let h = el["href"] as? String { scanParts.append(h) }
                }
            } else if let lines = out["dom_lines"] as? [String] {
                scanParts.append(contentsOf: lines)
            }
            let hits = OutputGuard.annotateInjectionSignals(&out, text: scanParts.joined(separator: " "))
            if !hits.isEmpty {
                recordPromptInjectionTaint(origin: CUSession.originOfURL(out["url"] as? String), signals: hits)
            }
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "extract_page":
            let cleanMode = (args["clean"] as? Bool) ?? true
            let structuredMode = (args["structured"] as? Bool) ?? false
            let maxBytes = try parseStrictInt(args["max_bytes"])
            if let mb = maxBytes, mb < 1 {
                throw CUError(.invalidParams, "cu_chrome(action:'extract_page') max_bytes must be >= 1.")
            }
            out = try chromeBridge.extractPage(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, clean: cleanMode, structured: structuredMode, maxBytes: maxBytes)
            var pageParts: [String] = []
            if let title = out["title"] as? String { pageParts.append(title) }
            if let h1 = out["h1"] as? String { pageParts.append(h1) }
            if let headings = out["headings"] as? [String] { pageParts.append(contentsOf: headings) }
            if let links = out["links"] as? [[String: Any]] {
                for ln in links {
                    if let lt = ln["text"] as? String { pageParts.append(lt) }
                    if let lh = ln["href"] as? String { pageParts.append(lh) }
                }
            }
            if let pageText = out["text"] as? String {
                recordScreenSecrets(from: pageText, replace: true)
                pageParts.append(pageText)
            }
            if structuredMode {
                if let hyd = out["hydration_state"] {
                    let s = (hyd as? String) ?? JSONCodec.stringify(hyd, pretty: false)
                    if !s.isEmpty { pageParts.append(s) }
                }
                if let hp = out["hydration_preview"] as? String, !hp.isEmpty {
                    pageParts.append(hp)
                }
                if let md = out["microdata"] {
                    pageParts.append(JSONCodec.stringify(md, pretty: false))
                }
                if let tbls = out["tables"] {
                    pageParts.append(JSONCodec.stringify(tbls, pretty: false))
                }
            }
            let hits = OutputGuard.annotateInjectionSignals(&out, text: pageParts.joined(separator: " "))
            if !hits.isEmpty {
                recordPromptInjectionTaint(origin: CUSession.originOfURL(out["url"] as? String), signals: hits)
            }
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "eval":
            guard let js = args["js"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'eval') requires js.")
            }
            let evalArgs = args["args"]
            out = try chromeBridge.evalJS(js, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash, evalArgs: evalArgs)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "click_index":
            guard let idx = try parseStrictInt(args["index"]) else {
                throw CUError(.invalidParams, "cu_chrome(action:'click_index') requires integer index.")
            }
            switch try chromeBridge.clickIndexSinglePass(index: idx, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash, allowDestructive: false) {
            case .clicked(let clickedOut):
                out = clickedOut
            case .needsConfirmCheck(let ch):
                if let destructive = SecurityPolicy.destructiveActionReason(label: ch.label, keyCombo: nil, dialogContext: ch.dialogContext) {
                    try enforceConfirmGate(
                        tool: "cu_chrome",
                        args: args,
                        stateBinding: "chrome:click_index:\(tabId ?? 0):\(ch.domHash):\(idx)",
                        reason: destructive,
                        preview: "click_index [\(idx)] \(ch.tag) '\(ch.label)'"
                    )
                }
                out = try chromeBridge.clickIndex(index: idx, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash ?? ch.domHash, allowDestructive: true)
            }
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "type_index":
            guard let idx = try parseStrictInt(args["index"]) else {
                throw CUError(.invalidParams, "cu_chrome(action:'type_index') requires integer index.")
            }
            guard let text = args["text"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'type_index') requires text.")
            }
            let clearFirst = (args["clear_first"] as? Bool) ?? true
            out = try chromeBridge.typeIndex(index: idx, text: text, clearFirst: clearFirst, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "fill_fields":
            guard let rawFields = args["fields"] as? [[String: Any]], !rawFields.isEmpty else {
                throw CUError(.invalidParams, "cu_chrome(action:'fill_fields') requires non-empty 'fields' array of {index, text, clear_first?}.")
            }
            guard rawFields.count <= 50 else {
                throw CUError(.invalidParams, "cu_chrome(action:'fill_fields') allows at most 50 fields per batch.")
            }
            var parsedFields: [(index: Int, text: String, clearFirst: Bool)] = []
            parsedFields.reserveCapacity(rawFields.count)
            for item in rawFields {
                guard let idx = try parseStrictInt(item["index"]), idx >= 0 else {
                    throw CUError(.invalidParams, "Each field in fill_fields requires integer index >= 0.")
                }
                guard let text = item["text"] as? String else {
                    throw CUError(.invalidParams, "Each field in fill_fields requires string text.")
                }
                let clearFirst = (item["clear_first"] as? Bool) ?? true
                parsedFields.append((index: idx, text: text, clearFirst: clearFirst))
            }
            out = try chromeBridge.fillFields(fields: parsedFields, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "webmcp_list":
            out = try chromeBridge.webmcpList(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains)
        case "webmcp_call":
            guard let toolName = args["tool_name"] as? String, !toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CUError(.invalidParams, "cu_chrome(action:'webmcp_call') requires tool_name.")
            }
            let toolArgs = (args["tool_args"] as? [String: Any]) ?? [:]
            if let destructive = SecurityPolicy.destructiveActionReason(label: toolName, keyCombo: nil) {
                try enforceConfirmGate(
                    tool: "cu_chrome",
                    args: args,
                    stateBinding: "chrome:webmcp_call:\(tabId ?? 0):\(toolName)",
                    reason: destructive,
                    preview: "webmcp_call \(toolName)"
                )
            }
            out = try chromeBridge.webmcpCall(toolName: toolName, toolArgs: toolArgs, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash)
        case "audit_layout":
            out = try chromeBridge.auditLayout(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains)
        case "upload_file":
            guard let path = args["path"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'upload_file') requires path.")
            }
            let taint = snapshotTaintState()
            let strictTaint = TandemEnv.get("TANDEM_STRICT_TAINT", legacy: "AGY_CU_STRICT_TAINT") == "1"
            let tabURL = tabId.flatMap { ownedResources.ownedChromeTab($0)?.lastAgentURL }
            let crossOriginTaint = strictTaint && taint.origin != nil && CUSession.originOfURL(tabURL) != taint.origin
            if taint.detected || crossOriginTaint {
                let reason = taint.detected
                    ? "Untrusted content contained prompt-injection signals (\(taint.signals.joined(separator: ", "))); confirm before uploading local file."
                    : "Cross-origin upload after reading untrusted origin '\(taint.origin ?? "")'; confirm before uploading local file."
                try enforceConfirmGate(
                    tool: "cu_chrome",
                    args: args,
                    stateBinding: "taint:upload_file:\(tabId ?? 0):\(path)",
                    reason: reason,
                    preview: "upload_file \(URL(fileURLWithPath: path).lastPathComponent)",
                    extraDetails: ["injection_signals": taint.signals, "taint_origin": taint.origin ?? ""]
                )
            }
            let selector = args["selector"] as? String
            let triggerSelector = args["trigger_selector"] as? String
            let dropSelector = args["drop_selector"] as? String
            out = try chromeBridge.uploadFile(
                path: path,
                selector: selector,
                triggerSelector: triggerSelector,
                dropSelector: dropSelector,
                windowIndex: wIdx,
                tabIndex: tIdx,
                tabId: tabId,
                expectedUrlContains: expectedUrlContains,
                expectedDomHash: expectedDomHash
            )
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "close_tab":
            let targetTid: Int
            if let explicitTabId {
                targetTid = explicitTabId
            } else if wIdx != nil || tIdx != nil {
                targetTid = try chromeBridge.resolveTabId(windowIndex: wIdx, tabIndex: tIdx)
            } else if let recentTid = ownedResources.mostRecentOwnedTabId() {
                targetTid = recentTid
            } else {
                throw CUError(.invalidParams, "cu_chrome(action:'close_tab') requires tab_id (or window_index/tab_index).")
            }
            let ownedEntry = ownedResources.ownedChromeTab(targetTid)
            if ownedEntry == nil && !allowUnowned {
                throw CUError(.outOfScope, "Chrome tab \(targetTid) was not opened by this session. Pass allow_unowned: true to close it explicitly.")
            }
            let expectedHost = ownedEntry.map { ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL) }
            let closeRes = try chromeBridge.closeTab(
                tabId: targetTid,
                expectedHost: expectedHost,
                checkUserViewing: CUSession.shouldCheckUserViewing(
                    openedInForeground: ownedEntry?.openedInForeground ?? false,
                    implicitCleanup: false,
                    force: forceClose
                ),
                skipHostCheck: forceClose || allowUnowned
            )
            let isClosed = (closeRes.status == "CLOSED" || closeRes.status == "ALREADY_CLOSED")
            if isClosed {
                leaseTable?.releaseTab(targetTid, clientId: clientId)
                ownedResources.removeChromeTab(tabId: targetTid)
                journal.recordTabClosed(tabId: targetTid)
            } else if closeRes.status == "SKIPPED_USER_VIEWING" || closeRes.status == "SKIPPED_USER_NAVIGATED" {
                ownedResources.pinChromeTab(tabId: targetTid, reason: closeRes.status.lowercased())
                journal.recordTabPinned(tabId: targetTid, reason: closeRes.status.lowercased())
            }
            out = [
                "ok": isClosed,
                "action": "close_tab",
                "tab_id": targetTid,
                "closed": isClosed,
                "reason": closeRes.status.lowercased(),
                "url": closeRes.url
            ]
        case "close_window":
            guard let targetWinId = chromeWinIdParam else {
                throw CUError(.invalidParams, "cu_chrome(action:'close_window') requires chrome_window_id.")
            }
            let ownedInWin = ownedResources.ownedTabs(inWindowId: targetWinId)
            if ownedInWin.isEmpty && !allowUnowned {
                throw CUError(.outOfScope, "Chrome window \(targetWinId) has no session-owned tabs. Pass allow_unowned: true to close it explicitly.")
            }
            let ownedSet = Set(ownedInWin.map(\.tabId))
            let hostByTabId: [Int: String] = Dictionary(uniqueKeysWithValues: ownedInWin.map {
                ($0.tabId, ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL))
            })
            out = try chromeBridge.closeWindow(
                chromeWindowId: targetWinId,
                ownedTabIds: ownedSet,
                expectedHostByTabId: hostByTabId,
                allowUnowned: allowUnowned,
                force: forceClose
            )
            if let closedIds = out["closed_tab_ids"] as? [Int] {
                for tid in closedIds {
                    leaseTable?.releaseTab(tid, clientId: clientId)
                    ownedResources.removeChromeTab(tabId: tid)
                    journal.recordTabClosed(tabId: tid)
                }
            }
            if let skipped = out["skipped_tabs"] as? [[String: Any]] {
                for item in skipped {
                    if let tid = item["tab_id"] as? Int,
                       let rsn = item["reason"] as? String {
                        ownedResources.pinChromeTab(tabId: tid, reason: rsn)
                        journal.recordTabPinned(tabId: tid, reason: rsn)
                    }
                }
            }
        case "console_errors":
            let urlContains = args["url_contains"] as? String
            out = chromeBridge.consoleErrors(urlContains: urlContains, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId)
        case "network_errors":
            let urlContains = args["url_contains"] as? String
            out = chromeBridge.networkErrors(urlContains: urlContains, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId)
        case "network_responses":
            let urlContains = args["url_contains"] as? String
            let filterURL = args["filter_url"] as? String
            let sinceActionSeq = try parseStrictInt(args["since_action_seq"])
            let port = (try parseStrictInt(args["cdp_port"])) ?? ChromeCDPClient.defaultPort
            out = chromeBridge.networkResponses(urlContains: urlContains, filterURL: filterURL, sinceActionSeq: sinceActionSeq, port: port)
        case "network_body":
            guard let reqId = args["request_id"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'network_body') requires request_id.")
            }
            let urlContains = args["url_contains"] as? String
            let port = (try parseStrictInt(args["cdp_port"])) ?? ChromeCDPClient.defaultPort
            let maxBytes = try parseStrictInt(args["max_bytes"])
            if let maxBytes, maxBytes < 1 {
                throw CUError(.invalidParams, "cu_chrome(action:'network_body') max_bytes must be >= 1.")
            }
            let strictLimit = (args["strict_limit"] as? Bool) ?? false
            out = chromeBridge.networkBody(requestId: reqId, urlContains: urlContains, port: port, maxBytes: maxBytes, strictLimit: strictLimit)
            if let bodyStr = out["body"] as? String, !bodyStr.isEmpty {
                let hits = OutputGuard.annotateInjectionSignals(&out, text: bodyStr)
                if !hits.isEmpty {
                    recordPromptInjectionTaint(origin: CUSession.originOfURL(out["url"] as? String), signals: hits)
                }
            }
        case "headless_scrape":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'headless_scrape') requires url.")
            }
            let js = args["js"] as? String
            let captureNetwork = (args["capture_network"] as? Bool) ?? true
            let structuredMode = (args["structured"] as? Bool) ?? false
            let waitMs = (try parseStrictInt(args["timeout_ms"])) ?? 4000
            let port = (try parseStrictInt(args["cdp_port"])) ?? 9223
            out = try chromeBridge.headlessScrape(url: url, js: js, captureNetwork: captureNetwork, structured: structuredMode, waitMs: waitMs, port: port)
            var scanParts: [String] = []
            if let resObj = out["result"] as? [String: Any] {
                if let t = resObj["text"] as? String { scanParts.append(t) }
                if let h = resObj["h1"] as? String { scanParts.append(h) }
                if structuredMode {
                    if let hyd = resObj["hydration_state"] {
                        let s = (hyd as? String) ?? JSONCodec.stringify(hyd, pretty: false)
                        if !s.isEmpty { scanParts.append(s) }
                    }
                    if let hp = resObj["hydration_preview"] as? String, !hp.isEmpty {
                        scanParts.append(hp)
                    }
                    if let md = resObj["microdata"] {
                        scanParts.append(JSONCodec.stringify(md, pretty: false))
                    }
                    if let tbls = resObj["tables"] {
                        scanParts.append(JSONCodec.stringify(tbls, pretty: false))
                    }
                }
            } else if let resStr = out["result"] as? String {
                scanParts.append(resStr)
            }
            if !scanParts.isEmpty {
                let hits = OutputGuard.annotateInjectionSignals(&out, text: scanParts.joined(separator: " "))
                if !hits.isEmpty {
                    recordPromptInjectionTaint(origin: CUSession.originOfURL(out["url"] as? String), signals: hits)
                }
            }
        case "read_spill":
            guard let spillId = args["spill_id"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'read_spill') requires spill_id.")
            }
            let ptr = args["json_pointer"] as? String
            let contains = args["contains"] as? String
            let offset = (try parseStrictInt(args["offset"])) ?? 0
            let limit = (try parseStrictInt(args["limit"])) ?? 12_000
            out = try OutputGuard.SpillStore.shared.read(spillId: spillId, jsonPointer: ptr, contains: contains, offset: offset, limit: limit)
            OutputGuard.attachTaintMetadata(&out, source: "chrome_read_spill")
            var spillScan = ""
            if let c = out["content"] as? String { spillScan = c }
            else if let rows = out["rows"] { spillScan = JSONCodec.stringify(rows, pretty: false) }
            if !spillScan.isEmpty {
                let hits = OutputGuard.annotateInjectionSignals(&out, text: spillScan)
                if !hits.isEmpty {
                    recordPromptInjectionTaint(origin: nil, signals: hits)
                }
            }
        case "downloads":
            let path = args["path"] as? String
            let expectedFormat = args["expected_format"] as? String
            let enable = args["enable"] as? Bool
            if readOnly && enable == true && (path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                throw CUError(.readOnlyBlocked, "Read-only mode is active; enabling CDP download tracking is blocked.", details: ["read_only": true, "action": "downloads", "enable": true])
            }
            let urlContains = args["url_contains"] as? String
            let port = (try parseStrictInt(args["cdp_port"])) ?? ChromeCDPClient.defaultPort
            out = try chromeBridge.downloads(path: path, expectedFormat: expectedFormat, enable: enable, urlContains: urlContains, port: port)
        case "send_to_back":
            out = try chromeBridge.sendWindowToBack(
                chromeWindowId: chromeWinIdParam,
                tabId: tabId,
                windowIndex: wIdx,
                fallbackPromoteApp: chromeProc.map { proc in { self.ax.sendWindowToBack(targetPid: proc.pid, targetWindowId: nil, policy: self.policy) } }
            )
        default:
            throw CUError(.invalidParams, "Unsupported cu_chrome action '\(action)'. Expected tabs|focus_tab|send_to_back|new_tab|new_window|navigate|dom_snapshot|extract_page|eval|click_index|type_index|fill_fields|webmcp_list|webmcp_call|audit_layout|upload_file|close_tab|close_window|console_errors|network_errors|network_responses|network_body|headless_scrape|read_spill|downloads.")
        }
        if let actionSeq, out["action_seq"] == nil {
            out["action_seq"] = actionSeq
        }
        if let preActionTuckResult {
            out["send_to_back"] = preActionTuckResult
        }

        if let expectSpec, ["navigate", "eval", "upload_file", "click_index", "type_index", "fill_fields", "webmcp_call"].contains(action) {
            do {
                let evidence = try chromeBridge.verifyExpect(
                    expectSpec,
                    windowIndex: wIdx,
                    tabIndex: tIdx,
                    tabId: (out["tab_id"] as? Int) ?? tabId,
                    expectedUrlContains: expectedUrlContains
                )
                out["expect_verified"] = true
                out["expect_evidence"] = evidence
            } catch let predErr as CUError {
                var enriched = predErr.details
                if let beforePopupTabIds {
                    let popups = collectOpenedPopups(beforeTabIds: beforePopupTabIds, sleepBrief: false)
                    out["opened_tab_ids"] = popups.ids
                    out["opened_tabs"] = popups.tabs
                    enriched["opened_tab_ids"] = popups.ids
                    enriched["opened_tabs"] = popups.tabs
                }
                enriched["action_result"] = out
                enriched["dispatch_status"] = DispatchStatus.dispatched.rawValue
                throw CUError(predErr.code, predErr.message, details: enriched)
            }
        }

        if let beforePopupTabIds {
            let popups = collectOpenedPopups(beforeTabIds: beforePopupTabIds, sleepBrief: expectSpec == nil)
            out["opened_tab_ids"] = popups.ids
            out["opened_tabs"] = popups.tabs
        }

        // Guard oversized Chrome outputs via spill-to-file truncation + untrusted taint envelope.
        if action == "extract_page" || action == "dom_snapshot" || action == "eval" || action == "network_body" || action == "headless_scrape" {
            let attachTaint = (action == "extract_page" || action == "dom_snapshot" || action == "headless_scrape")
                || (action == "network_body" && (out["ok"] as? Bool) == true)
            if attachTaint {
                OutputGuard.attachTaintMetadata(&out, source: "chrome_\(action)")
            }
            for key in ["text", "raw", "result", "body"] {
                if let s = out[key] as? String {
                    let tr = OutputGuard.truncateIfNeeded(s, label: "chrome-\(action)-\(key)")
                    if tr.truncated {
                        out[key] = tr.text
                        out["truncated"] = true
                        let origBytes = (out["body_bytes"] as? Int) ?? 0
                        out["total_bytes"] = max(origBytes, tr.totalBytes)
                        if origBytes > tr.totalBytes {
                            out["spill_bytes"] = tr.totalBytes
                        }
                        if let fp = tr.fullPath { out["full_output_path"] = fp }
                        if let sid = tr.spillId { out["spill_id"] = sid }
                        if let sh = tr.sha256 { out["spill_sha256"] = sh }
                    }
                } else if (key == "result") && (action == "headless_scrape" || action == "eval"),
                          let obj = out[key], !(obj is NSNull),
                          JSONSerialization.isValidJSONObject(obj) {
                    let encoded = JSONCodec.stringify(obj, pretty: false)
                    let tr = OutputGuard.truncateIfNeeded(encoded, label: "chrome-\(action)-\(key)")
                    if tr.truncated {
                        out[key] = tr.text
                        out["truncated"] = true
                        out["total_bytes"] = tr.totalBytes
                        if let fp = tr.fullPath { out["full_output_path"] = fp }
                        if let sid = tr.spillId { out["spill_id"] = sid }
                        if let sh = tr.sha256 { out["spill_sha256"] = sh }
                    }
                }
            }
        }

        if closeAfter && tabTargetedActions.contains(action),
           let targetTid = (out["tab_id"] as? Int) ?? tabId,
           let ownedEntry = ownedResources.ownedChromeTab(targetTid),
           ownedEntry.ephemeral,
           ownedEntry.pinnedReason == nil {
            let expectedHost = ChromeBridge.expectedHostForClose(initialURL: ownedEntry.initialURL, lastAgentURL: ownedEntry.lastAgentURL)
            if let closeRes = try? chromeBridge.closeTab(
                tabId: targetTid,
                expectedHost: expectedHost,
                checkUserViewing: CUSession.shouldCheckUserViewing(
                    openedInForeground: ownedEntry.openedInForeground,
                    implicitCleanup: false
                ),
                skipHostCheck: false
            ) {
                let isClosed = (closeRes.status == "CLOSED" || closeRes.status == "ALREADY_CLOSED")
                if isClosed {
                    leaseTable?.releaseTab(targetTid, clientId: clientId)
                    ownedResources.removeChromeTab(tabId: targetTid)
                    journal.recordTabClosed(tabId: targetTid)
                } else if closeRes.status == "SKIPPED_USER_VIEWING" || closeRes.status == "SKIPPED_USER_NAVIGATED" {
                    ownedResources.pinChromeTab(tabId: targetTid, reason: closeRes.status.lowercased())
                    journal.recordTabPinned(tabId: targetTid, reason: closeRes.status.lowercased())
                }
                out["auto_closed"] = isClosed
                if !isClosed {
                    out["auto_close_reason"] = closeRes.status.lowercased()
                }
            } else {
                out["auto_closed"] = false
                out["auto_close_reason"] = "close_failed"
            }
        }

        let effTabId = (out["tab_id"] as? Int) ?? tabId
        if let hint = recordChromeOptimizationStreak(action: action, tabId: effTabId, inScript: inScript) {
            out["optimization_hint"] = hint
        }

        let openOwnedCount = ownedResources.ephemeralUnpinnedChromeTabCount()
        if openOwnedCount > 0 {
            out["open_owned_tabs"] = openOwnedCount
        }

        if isForegroundChrome {
            try input.watchdog.checkForUserTakeover()
        }

        if out["backend"] == nil {
            out["backend"] = chromeBridge.lastAppleScriptBackend
        }

        var chromeAuditExtra: [String: Any] = ["backend": chromeBridge.lastAppleScriptBackend]
        if let ms = timer?.snapshot()["total"] {
            chromeAuditExtra["timing_ms"] = (ms * 100.0).rounded() / 100.0
        }
        audit.record(
            tool: "cu_chrome",
            windowId: scopedWindowId,
            bundleId: "com.google.Chrome",
            ok: true,
            method: action,
            targetSummary: action,
            extra: chromeAuditExtra
        )
        return ToolResponse(payload: out)
    }

    private func handleFilePick(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        try requireForegroundAccess(for: "cu_file_pick")

        guard let rawPath = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            throw CUError(.invalidParams, "cu_file_pick requires non-empty 'path'.")
        }
        let expandedPath = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL.path
        if let sensitive = SecurityPolicy.isSensitiveFilePath(expandedPath) {
            throw CUError(.needsHuman, sensitive, details: ["path": expandedPath])
        }
        let taint = snapshotTaintState()
        if taint.detected {
            try enforceConfirmGate(
                tool: "cu_file_pick",
                args: args,
                stateBinding: "taint:file_pick:\(expandedPath)",
                reason: "Untrusted content contained prompt-injection signals (\(taint.signals.joined(separator: ", "))); confirm before picking local file.",
                preview: "cu_file_pick \(URL(fileURLWithPath: expandedPath).lastPathComponent)",
                extraDetails: ["injection_signals": taint.signals, "taint_origin": taint.origin ?? ""]
            )
        }
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw CUError(.invalidParams, "File does not exist at path '\(expandedPath)'.")
        }

        let confirmOpen = (args["confirm_open"] as? Bool) ?? true
        let timeoutMs = max(1000, min(15_000, (args["timeout_ms"] as? NSNumber)?.intValue ?? 6000))

        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let (sheetEl, rawSheetFrame) = ax.findOpenSheet(in: scope.axWindow) else {
            throw CUError(.outOfScope, "No open macOS file picker sheet (AXSheet) found in scoped window. Click the upload/file button first.")
        }

        let beforeSnap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: bumpEpoch(),
            maxNodes: 250,
            webOnly: false,
            rootElement: sheetEl
        )
        lastSnapshot = beforeSnap
        let sheetFrame = (rawSheetFrame.width > 0 && rawSheetFrame.height > 0) ? rawSheetFrame : scope.descriptor.frame

        // Focus host window and click inside the sheet's file list (avoiding toolbar Back/Forward buttons) so NSOpenPanel owns cmd+shift+g.
        input.focusAppAndWindow(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        _ = ax.performRaise(sheetEl)
        let listNode = beforeSnap.nodes.first { $0.role == "AXOutline" || $0.role == "AXBrowser" || $0.role == "AXScrollArea" }
        let focusPt = listNode?.frame.center ?? CoordinateSpace.globalPoint(
            x: sheetFrame.x + sheetFrame.width * 0.5,
            y: sheetFrame.y + sheetFrame.height * 0.45
        )
        if scope.descriptor.frame.contains(focusPt, tolerance: 1.5) {
            try input.click(at: focusPt, button: .left, count: 1, modifiers: [], restoreCursor: true)
        }
        usleep(120_000)

        var goFieldEl: AXUIElement?
        var goSnap: AXSnapshot?
        for attempt in 0..<2 {
            if attempt == 1 {
                // Escape any search field that might have stolen focus before retrying Go-to-Folder.
                try? input.pressKeyCombo("escape")
                usleep(120_000)
            }
            try input.pressKeyCombo("cmd+shift+g")
            usleep(250_000)

            let goDeadline = Date().addingTimeInterval(2.0)
            while Date() < goDeadline {
                guard let (curSheetEl, _) = ax.findOpenSheet(in: scope.axWindow) else { break }
                let snap = ax.captureSnapshot(
                    windowId: scope.descriptor.windowId,
                    pid: scope.descriptor.pid,
                    axWindow: scope.axWindow,
                    epoch: bumpEpoch(),
                    maxNodes: 300,
                    webOnly: false,
                    rootElement: curSheetEl
                )
                goSnap = snap
                let candidates = snap.nodes.filter { node in
                    let inSheet = sheetFrame.contains(node.frame.center, tolerance: 32.0)
                    guard inSheet && !node.isSecret else { return false }
                    let isInput = (node.role == "AXComboBox" || node.role == "AXTextField")
                    let desc = "\(node.title) \(node.descriptionText) \(node.valueText)".lowercased()
                    return isInput && !desc.contains("search")
                }
                if let hit = candidates.first(where: { $0.focused && ($0.role == "AXComboBox" || $0.frame.y < sheetFrame.y + 180) })
                    ?? candidates.first(where: { $0.role == "AXComboBox" })
                    ?? candidates.first(where: { $0.focused })
                    ?? candidates.first {
                    goFieldEl = snap.elementsByRef[hit.ref]
                    break
                }
                usleep(120_000)
            }
            if goFieldEl != nil { break }
        }

        guard let fieldEl = goFieldEl else {
            throw CUError(.actionFailed, "Opened NSOpenPanel sheet, but cmd+shift+g Go-to-Folder input field did not appear; refusing to type path blindly.")
        }

        _ = ax.performFocus(fieldEl)
        try input.pressKeyCombo("cmd+a")
        usleep(20_000)
        try input.typeUnicodeText(expandedPath)
        usleep(220_000)
        try input.pressKeyCombo("return")
        usleep(250_000)

        var clickedOpen = false
        var sheetClosed = false
        let openDeadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < openDeadline {
            guard let (curSheetEl, curSheetFrame) = ax.findOpenSheet(in: scope.axWindow) else {
                sheetClosed = true
                break
            }
            let activeFrame = (curSheetFrame.width > 0 && curSheetFrame.height > 0) ? curSheetFrame : sheetFrame
            let snap = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: bumpEpoch(),
                maxNodes: 300,
                webOnly: false,
                rootElement: curSheetEl
            )
            recordScreenSecrets(from: snap)
            lastSnapshot = snap
            if confirmOpen && !clickedOpen {
                let btn = snap.nodes.first { node in
                    guard node.role == "AXButton" && node.enabled else { return false }
                    guard activeFrame.contains(node.frame.center, tolerance: 8.0) else { return false }
                    let lbl = node.bestLabel.lowercased()
                    return lbl == "open" || lbl == "choose" || lbl == "upload" || lbl == "select"
                }
                if let btn, let el = snap.elementsByRef[btn.ref] {
                    if !ax.performPress(el) {
                        try input.click(at: btn.frame.center, button: .left, count: 1, modifiers: [], restoreCursor: true)
                    }
                    clickedOpen = true
                }
            } else if !confirmOpen {
                break
            }
            usleep(120_000)
        }

        if confirmOpen && !sheetClosed {
            let closeDeadline = Date().addingTimeInterval(2.5)
            while Date() < closeDeadline {
                if ax.findOpenSheet(in: scope.axWindow) == nil {
                    sheetClosed = true
                    break
                }
                usleep(120_000)
            }
        }

        if confirmOpen && !sheetClosed {
            throw CUError(.actionFailed, "Selected '\(expandedPath)' via Go to Folder, but NSOpenPanel sheet did not close before timeout.")
        }

        let totalDur = t0.duration(to: clock.now)
        let totalMs = Double(totalDur.components.seconds) * 1000.0 + Double(totalDur.components.attoseconds) / 1e15
        audit.record(
            tool: "cu_file_pick",
            windowId: scope.descriptor.windowId,
            bundleId: scope.descriptor.bundleId,
            ok: true,
            method: goSnap != nil && goFieldEl != nil ? "nsopenpanel_ax_goto" : "nsopenpanel_goto_keys",
            targetSummary: URL(fileURLWithPath: expandedPath).lastPathComponent,
            extra: ["timing_ms": (totalMs * 100.0).rounded() / 100.0]
        )
        return ToolResponse(payload: [
            "ok": true,
            "path": expandedPath,
            "sheet_closed": sheetClosed,
            "confirm_open": confirmOpen,
            "method": goFieldEl != nil ? "nsopenpanel_ax_goto" : "nsopenpanel_goto_keys",
            "elapsed_ms": (totalMs * 1000.0).rounded() / 1000.0
        ])
    }

    private func waitViaObserver(since seq: UInt64, timeoutMs: Int) -> (fired: Bool, notification: String?, elapsedMs: Double) {
        if eventObserver.isRunning {
            return eventObserver.waitForNotification(since: seq, timeoutMs: timeoutMs)
        }
        usleep(useconds_t(timeoutMs * 1000))
        return (false, nil, Double(timeoutMs))
    }

    private func finalizeMutation(
        tool: String,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: AXSnapshot,
        epochBefore: Int,
        method: String,
        resolvedTarget: String,
        startedAt: ContinuousClock.Instant,
        obsWait: (fired: Bool, notification: String?, elapsedMs: Double),
        auditExtra: [String: Any] = [:],
        targetRef: String? = nil
    ) throws -> ToolResponse {
        try input.watchdog.checkForUserTakeover()

        if !scopedBackground, let front = ax.frontmostAppInfo() {
            let exe = SecurityPolicy.executablePath(for: front.pid)
            if let denied = policy.deniedReason(
                pid: front.pid,
                bundleId: front.bundleId,
                appName: front.appName,
                executablePath: exe,
                checkAncestry: true
            ) {
                clearScope()
                throw CUError(
                    .focusEscapedToDeniedApp,
                    "Post-action focus escaped into denied app '\(front.appName)' (\(front.bundleId)): \(denied). Session released.",
                    details: ["frontmost_bundle_id": front.bundleId, "frontmost_pid": Int(front.pid)]
                )
            }
        }

        let clock = ContinuousClock()
        let axT0 = clock.now
        let epochAfter = bumpEpoch()
        let afterSnap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: epochAfter,
            maxNodes: 200,
            webOnly: scopedWebOnly,
            isBrowser: AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        )
        let axDur = axT0.duration(to: clock.now)
        let axMs = Double(axDur.components.seconds) * 1000.0 + Double(axDur.components.attoseconds) / 1e15
        lastSnapshot = afterSnap

        let totalDur = startedAt.duration(to: clock.now)
        let totalMs = Double(totalDur.components.seconds) * 1000.0 + Double(totalDur.components.attoseconds) / 1e15

        let changes = AXEngine.diff(before: beforeSnap, after: afterSnap, cap: 25)
        let outcome = AXEngine.analyzeMutationOutcome(
            tool: tool,
            targetRef: targetRef,
            before: beforeSnap,
            after: afterSnap,
            diffChanges: changes
        )
        var finalAuditExtra = auditExtra
        finalAuditExtra["timing_ms"] = (totalMs * 100.0).rounded() / 100.0
        audit.record(
            tool: tool,
            windowId: scope.descriptor.windowId,
            bundleId: scope.descriptor.bundleId,
            ok: true,
            method: method,
            targetSummary: resolvedTarget,
            extra: finalAuditExtra
        )

        return ToolResponse(payload: [
            "ok": true,
            "method": method,
            "resolved_target": resolvedTarget,
            "epoch_before": epochBefore,
            "epoch_after": epochAfter,
            "focus_ref": afterSnap.focusRef as Any,
            "changed": changes,
            "outcome": outcome.toDict(),
            "timing": [
                "total_ms": (totalMs * 1000.0).rounded() / 1000.0,
                "ax_ms": (axMs * 1000.0).rounded() / 1000.0,
                "observer_wait_ms": (obsWait.elapsedMs * 1000.0).rounded() / 1000.0,
                "observer_fired": obsWait.fired
            ]
        ])
    }
}

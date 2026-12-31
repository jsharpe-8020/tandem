import Darwin
import Foundation

/// Local-first, PostHog-style product analytics & RL feedback store for Tandem.
/// Records sanitized `tandem-event-v1` JSONL events off the hot path (never storing
/// raw URLs, query strings, typed text, JS snippets, selectors, or page contents),
/// aggregates latency/reliability insights, and emits deterministic RL hints.
public final class TelemetryStore: @unchecked Sendable {
    public static let schemaVersion = "tandem-event-v1"

    public static var defaultRootDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/tandem")
    }

    public static var defaultEventsPath: String {
        if let override = TandemEnv.get("TANDEM_TELEMETRY_PATH", legacy: "AGY_CU_TELEMETRY_PATH")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return (defaultRootDir as NSString).appendingPathComponent("telemetry/events.jsonl")
    }

    public static var defaultHintsPath: String {
        (defaultRootDir as NSString).appendingPathComponent("latest_rl_hints.json")
    }

    public static var isEnabledByEnv: Bool {
        guard let raw = TandemEnv.get("TANDEM_TELEMETRY", legacy: "AGY_CU_TELEMETRY")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return true
        }
        return !(raw == "0" || raw == "false" || raw == "off" || raw == "no")
    }

    public let storePath: String?
    public let hintsPath: String?
    public let sessionId: String
    public let distinctId: String
    public let pid: pid_t

    private let stateLock = NSLock()
    private let writeQueue = DispatchQueue(label: "tandem.telemetry", qos: .utility)
    private let hintsQueue = DispatchQueue(label: "tandem.telemetry.hints", qos: .background)
    private var hintsRefreshQueued: Bool = false
    private var pendingHintsRequest: (calls: Int, ts: String, version: String, sourcePath: String, hintsPath: String)?
    private let isoFormatter: ISO8601DateFormatter

    // Per-session in-memory rollup state for O(1) session_summary emission.
    private var seq: Int = 0
    private var prevToolAction: String?
    private var prevFailedToolAction: String?
    private var lastCallEndTime: CFAbsoluteTime?
    private var consecSameAction: Int = 0
    private var consecEval: Int = 0
    private var maxConsecEval: Int = 0
    private var evalStreakCalls: Int = 0
    private var totalCalls: Int = 0
    private var errorCalls: Int = 0
    private var totalTimingMs: Double = 0
    private var totalQueueWaitMs: Double = 0
    private var nonReleaseCalls: Int = 0
    private var lastSummaryNonReleaseCalls: Int = 0
    private var latenciesByToolAction: [String: [Double]] = [:]
    private var errorsByToolAction: [String: Int] = [:]
    private var errorCodes: [String: Int] = [:]
    private var domains: [String: Int] = [:]

    public init(
        storePath: String? = nil,
        hintsPath: String? = nil,
        sessionId: String = String(UUID().uuidString.prefix(8)).lowercased(),
        distinctId: String = "local",
        pid: pid_t = getpid(),
        respectEnv: Bool = false
    ) {
        if let explicit = storePath, !explicit.isEmpty, (!respectEnv || TelemetryStore.isEnabledByEnv) {
            self.storePath = explicit
        } else {
            self.storePath = nil
        }
        if let explicitHints = hintsPath, !explicitHints.isEmpty {
            self.hintsPath = explicitHints
        } else if self.storePath == TelemetryStore.defaultEventsPath {
            self.hintsPath = TelemetryStore.defaultHintsPath
        } else {
            self.hintsPath = nil
        }
        self.sessionId = sessionId
        self.distinctId = distinctId
        self.pid = pid
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt
    }

    /// Extract only the normalized hostname from a URL string (never path, query, fragment, or userinfo).
    public static func sanitizeDomain(from rawURL: String?) -> String? {
        guard let rawURL, !rawURL.isEmpty else { return nil }
        let host = ChromeBridge.normalizedHost(for: rawURL)
        return host.isEmpty ? nil : host
    }

    /// Record a single tool invocation into the session rollup and asynchronously persist to JSONL.
    public func recordToolCall(
        tool: String,
        action: String? = nil,
        ok: Bool,
        errorCode: String? = nil,
        timingMs: Double,
        queueWaitMs: Double = 0,
        phasesMs: [String: Double] = [:],
        backend: String? = nil,
        bundleId: String? = nil,
        rawURL: String? = nil,
        responseBytes: Int = 0,
        hasImage: Bool = false,
        background: Bool? = nil,
        ephemeral: Bool? = nil,
        dispatchStatus: String? = nil,
        stuckWarning: Bool = false,
        inScript: Bool = false,
        source: String? = nil,
        version: String = MCPServer.serverVersion
    ) {
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let cleanAction = (action ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let toolAction = cleanAction.isEmpty ? tool : "\(tool).\(cleanAction)"
        let safeTiming = timingMs.isFinite ? max(0, (timingMs * 100.0).rounded() / 100.0) : 0
        let safeQueue = queueWaitMs.isFinite ? max(0, (queueWaitMs * 100.0).rounded() / 100.0) : 0
        let domain = Self.sanitizeDomain(from: rawURL)
        let redactedCode = errorCode.map { ChromeCDPClient.redactMessage($0) }

        let ts: String
        let eventSeq: Int
        let prevTA: String?
        let msSincePrev: Double?
        let curConsec: Int
        let retryOfError: Bool

        stateLock.lock()
        seq += 1
        eventSeq = seq
        if inScript {
            prevTA = nil
            msSincePrev = nil
            curConsec = 1
            retryOfError = false
        } else {
            prevTA = prevToolAction
            if let lastEnd = lastCallEndTime {
                let rawDeltaMs = (nowAbs - lastEnd) * 1000.0
                let idleMs = max(0.0, rawDeltaMs - safeTiming)
                msSincePrev = rawDeltaMs >= 0 ? (idleMs * 10.0).rounded() / 10.0 : nil
            } else {
                msSincePrev = nil
            }
            if prevToolAction == toolAction {
                consecSameAction += 1
            } else {
                consecSameAction = 1
            }
            curConsec = consecSameAction
            if toolAction == "cu_chrome.eval" {
                consecEval += 1
                if consecEval > maxConsecEval { maxConsecEval = consecEval }
            } else {
                if consecEval >= 3 {
                    evalStreakCalls += consecEval
                }
                consecEval = 0
            }
            retryOfError = (prevFailedToolAction != nil && prevFailedToolAction == toolAction)
            prevToolAction = toolAction
            prevFailedToolAction = ok ? nil : toolAction
            lastCallEndTime = nowAbs

            totalCalls += 1
            if tool != "cu_release" {
                nonReleaseCalls += 1
            }
            if !ok {
                errorCalls += 1
                errorsByToolAction[toolAction, default: 0] += 1
                if let ec = redactedCode, !ec.isEmpty {
                    errorCodes[ec, default: 0] += 1
                }
            }
            totalTimingMs += safeTiming
            totalQueueWaitMs += safeQueue
            latenciesByToolAction[toolAction, default: []].append(safeTiming)
            if let d = domain {
                domains[d, default: 0] += 1
            }
        }
        ts = isoFormatter.string(from: Date())
        stateLock.unlock()

        guard let path = storePath else { return }

        var sanitizedPhases: [String: Double] = [:]
        for (k, v) in phasesMs where v.isFinite && v >= 0 {
            sanitizedPhases[k] = (v * 100.0).rounded() / 100.0
        }

        var props: [String: Any] = [
            "tool": tool,
            "tool_action": toolAction,
            "ok": ok,
            "timing_ms": safeTiming,
            "queue_wait_ms": safeQueue,
            "response_bytes": max(0, responseBytes),
            "has_image": hasImage,
            "seq": eventSeq,
            "consec_same_action": curConsec,
            "retry_of_error": retryOfError,
            "stuck_warning": stuckWarning,
            "gap_is_idle": true
        ]
        if inScript { props["in_script"] = true }
        let effectiveSource: String? = {
            if let s = source?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s.lowercased()
            }
            if let envSrc = TandemEnv.get("TANDEM_TELEMETRY_SOURCE", legacy: "AGY_CU_TELEMETRY_SOURCE")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envSrc.isEmpty {
                return envSrc.lowercased()
            }
            if let sc = TandemEnv.get("TANDEM_SELF_CHECK", legacy: "AGY_CU_SELF_CHECK")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               ["1", "true", "yes", "on"].contains(sc) {
                return "self_check"
            }
            if distinctId.lowercased() == "self_check" {
                return "self_check"
            }
            return nil
        }()
        if let effectiveSource { props["source"] = effectiveSource }
        if !cleanAction.isEmpty { props["action"] = cleanAction }
        if let ec = redactedCode, !ec.isEmpty { props["error_code"] = ec }
        if !sanitizedPhases.isEmpty { props["phases_ms"] = sanitizedPhases }
        if let backend, !backend.isEmpty { props["backend"] = backend }
        if let bundleId, !bundleId.isEmpty { props["bundle_id"] = bundleId }
        if let domain { props["domain"] = domain }
        if let background { props["background"] = background }
        if let ephemeral { props["ephemeral"] = ephemeral }
        if let prevTA { props["prev_tool_action"] = prevTA }
        if let msSincePrev { props["ms_since_prev"] = msSincePrev }
        if let dispatchStatus, !dispatchStatus.isEmpty { props["dispatch_status"] = dispatchStatus }

        let event: [String: Any] = [
            "schema": Self.schemaVersion,
            "event": "tool_call",
            "ts": ts,
            "version": version,
            "session_id": sessionId,
            "distinct_id": distinctId,
            "pid": Int(pid),
            "properties": props
        ]
        enqueueAppend(event, to: path)
    }

    /// Emit a rolled-up `session_summary` event (at most once per session) and update
    /// `latest_rl_hints.json` when the session recorded >= 3 calls.
    public func recordSessionSummary(reason: String = "clean", version: String = MCPServer.serverVersion) {
        let snapshot: (
            calls: Int, errs: Int, totalMs: Double, queueMs: Double,
            maxEval: Int, streakCalls: Int,
            topSlow: [[String: Any]], topErr: [[String: Any]],
            topDomains: [String], ts: String, shouldWriteHints: Bool
        )? = stateLock.withLock {
            if totalCalls == 0 || nonReleaseCalls <= lastSummaryNonReleaseCalls { return nil }
            lastSummaryNonReleaseCalls = nonReleaseCalls
            let finalStreakCalls = evalStreakCalls + (consecEval >= 3 ? consecEval : 0)
            let topSlow = latenciesByToolAction
                .map { (k, vals) -> (String, Double, Int) in (k, Self.percentile(vals, 50), vals.count) }
                .sorted { $0.1 > $1.1 }
                .prefix(5)
                .map { ["tool_action": $0.0, "p50_ms": Self.round2($0.1), "count": $0.2] as [String: Any] }
            let topErr = errorsByToolAction
                .sorted { $0.value > $1.value }
                .prefix(5)
                .map { ["tool_action": $0.key, "errors": $0.value] as [String: Any] }
            let topDomains = domains.sorted { $0.value > $1.value }.prefix(5).map { $0.key }
            return (
                totalCalls, errorCalls, totalTimingMs, totalQueueWaitMs,
                maxConsecEval, finalStreakCalls, topSlow, topErr, topDomains,
                isoFormatter.string(from: Date()), totalCalls >= 3
            )
        }

        guard let s = snapshot, let path = storePath else { return }

        let okRate = s.calls > 0 ? Self.round2(100.0 * Double(s.calls - s.errs) / Double(s.calls)) : 100.0
        let props: [String: Any] = [
            "reason": reason,
            "total_calls": s.calls,
            "error_calls": s.errs,
            "ok_rate_pct": okRate,
            "total_timing_ms": Self.round2(s.totalMs),
            "total_queue_wait_ms": Self.round2(s.queueMs),
            "max_consec_eval": s.maxEval,
            "eval_streak_calls": s.streakCalls,
            "top_slow": s.topSlow,
            "top_errors": s.topErr,
            "domains": s.topDomains
        ]
        let event: [String: Any] = [
            "schema": Self.schemaVersion,
            "event": "session_summary",
            "ts": s.ts,
            "version": version,
            "session_id": sessionId,
            "distinct_id": distinctId,
            "pid": Int(pid),
            "properties": props
        ]
        enqueueAppend(event, to: path)

        if s.shouldWriteHints, let hPath = hintsPath {
            let req = (calls: s.calls, ts: s.ts, version: version, sourcePath: path, hintsPath: hPath)
            // Run on writeQueue first so the session_summary JSONL append finishes before hintsQueue reads events.jsonl.
            writeQueue.async {
                let shouldEnqueue = self.stateLock.withLock { () -> Bool in
                    self.pendingHintsRequest = req
                    if self.hintsRefreshQueued { return false }
                    self.hintsRefreshQueued = true
                    return true
                }
                guard shouldEnqueue else { return }
                self.hintsQueue.async {
                    while true {
                        let nextReq = self.stateLock.withLock { () -> (calls: Int, ts: String, version: String, sourcePath: String, hintsPath: String)? in
                            guard let pending = self.pendingHintsRequest else {
                                self.hintsRefreshQueued = false
                                return nil
                            }
                            self.pendingHintsRequest = nil
                            return pending
                        }
                        guard let current = nextReq else { break }
                        let insights = Self.computeInsights(fromPath: current.sourcePath)
                        let recs = (insights["recommendations"] as? [[String: Any]]) ?? []
                        let hintsObj: [String: Any] = [
                            "schema": "tandem-rl-hints-v1",
                            "updated_at": current.ts,
                            "version": current.version,
                            "last_session_id": self.sessionId,
                            "last_session_calls": current.calls,
                            "kpis": (insights["kpis"] as? [String: Any]) ?? [:],
                            "recommendations": Array(recs.prefix(8))
                        ]
                        Self.writeFileAtomic(JSONCodec.stringify(hintsObj, pretty: true) + "\n", to: current.hintsPath)
                    }
                }
            }
        }
    }

    /// Block briefly until queued telemetry writes hit disk (called during `cu_release`/shutdown).
    /// When `includeHints` is false, returns as soon as the JSONL append finishes without blocking on full-history insights parsing.
    public func flush(timeoutSec: Double = 1.5, includeHints: Bool = true) {
        let totalBudget = max(0.1, min(5.0, timeoutSec))
        let start = CFAbsoluteTimeGetCurrent()
        let writeSem = DispatchSemaphore(value: 0)
        writeQueue.async {
            writeSem.signal()
        }
        _ = writeSem.wait(timeout: .now() + totalBudget)
        guard includeHints else { return }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let remaining = max(0.05, totalBudget - elapsed)
        let hintsSem = DispatchSemaphore(value: 0)
        hintsQueue.async {
            hintsSem.signal()
        }
        _ = hintsSem.wait(timeout: .now() + remaining)
    }

    private func enqueueAppend(_ event: [String: Any], to path: String) {
        let line = JSONCodec.stringify(event) + "\n"
        guard let data = line.data(using: .utf8) else { return }
        writeQueue.async {
            Self.appendSafe(data: data, to: path)
        }
    }

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func ensureSafeParentDir(for path: String) -> Bool {
        guard let validated = try? SafeFileSink.validateWritePath(path) else { return false }
        do {
            try SafeFileSink.ensureSafeParentDir(for: validated, mode: 0o700)
            let stdParent = URL(fileURLWithPath: (validated as NSString).deletingLastPathComponent).standardizedFileURL.path
            let stdDefaultRoot = URL(fileURLWithPath: defaultRootDir).standardizedFileURL.path
            let stdDefaultTel = (stdDefaultRoot as NSString).appendingPathComponent("telemetry")
            if stdParent == stdDefaultRoot || stdParent == stdDefaultTel {
                _ = Darwin.chmod(stdParent, 0o700)
            }
            return true
        } catch {
            return false
        }
    }

    private static func appendSafe(data: Data, to path: String) {
        guard let validated = try? SafeFileSink.validateWritePath(path),
              ensureSafeParentDir(for: validated) else { return }
        let fd = Darwin.open(validated, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private static func writeFileAtomic(_ content: String, to path: String) {
        guard let data = content.data(using: .utf8) else { return }
        try? SafeFileSink.writeFileSafe(data: data, to: path, mode: 0o600)
    }

    // MARK: - Native Insights & RL Recommendation Engine

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    public static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clamped = max(0.0, min(100.0, p))
        let idx = min(sorted.count - 1, max(0, Int(((clamped / 100.0) * Double(sorted.count - 1)).rounded())))
        return sorted[idx]
    }

    /// Parse a compact duration string like `"24h"`, `"7d"`, `"30d"`, `"90m"`.
    public static func parseSinceSeconds(_ spec: String) -> TimeInterval? {
        let s = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.count >= 2 else { return nil }
        let unit = s.last!
        guard let val = Double(s.dropLast()), val > 0, val.isFinite else { return nil }
        switch unit {
        case "s": return val
        case "m": return val * 60
        case "h": return val * 3600
        case "d": return val * 86400
        default: return nil
        }
    }

    private struct ActionAgg {
        var count = 0
        var errCount = 0
        var timings: [Double] = []
        var queueWaits: [Double] = []
        var totalBytes = 0
        var backends: [String: Int] = [:]
        var errorCodes: [String: Int] = [:]
    }

    private struct ClientAgg {
        var calls = 0
        var errCount = 0
        var timings: [Double] = []
        var evalRunBySession: [String: Int] = [:]
        var evalStreakCalls = 0
    }

    private final class ISODateParser: @unchecked Sendable {
        static let shared = ISODateParser()
        private let lock = NSLock()
        private let frac: ISO8601DateFormatter
        private let plain: ISO8601DateFormatter

        private init() {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.frac = f
            let p = ISO8601DateFormatter()
            p.formatOptions = [.withInternetDateTime]
            self.plain = p
        }

        func parse(_ raw: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return frac.date(from: raw) ?? plain.date(from: raw)
        }
    }

    private struct SavingsRow: Sendable {
        let sid: String
        let ts: Date
        let toolAction: String
        let ok: Bool
        let timingMs: Double
        let respBytes: Int
        let backend: String?
        let explicitInScript: Bool
        let hasGapIsIdle: Bool
        var isNested: Bool
    }

    private struct SavingsCacheKey: Hashable, Sendable {
        let path: String
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
        let includeSelfCheck: Bool
    }

    private final class SavingsCache: @unchecked Sendable {
        static let shared = SavingsCache()
        private let lock = NSLock()
        private var entries: [SavingsCacheKey: [SavingsRow]] = [:]
        private var order: [SavingsCacheKey] = []
        private let maxEntries = 8

        func get(_ key: SavingsCacheKey) -> [SavingsRow]? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ key: SavingsCacheKey, rows: [SavingsRow]) {
            lock.lock()
            defer { lock.unlock() }
            if entries[key] == nil {
                order.append(key)
                while order.count > maxEntries {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
            }
            entries[key] = rows
        }
    }

    private static let savingsMaxCallMs = 120_000.0
    private static let savingsObsCreditShare = 0.50
    private static let savingsObsTokensSaved = 1200.0
    private static let savingsObsSecondsSaved = 2.2
    private static let savingsBatchCreditShare = 0.60
    private static let savingsBatchTokensSaved = 350.0
    private static let savingsBatchSecondsSaved = 5.0
    private static let savingsDirectAESecondsSaved = 0.20
    private static let savingsCharsPerToken = 4.0

    private static func savingsModelMeta() -> [String: Any] {
        [
            "max_call_ms": savingsMaxCallMs,
            "chars_per_token": savingsCharsPerToken,
            "obs_ax_credit_share": savingsObsCreditShare,
            "obs_ax_tokens": savingsObsTokensSaved,
            "obs_ax_seconds": savingsObsSecondsSaved,
            "batch_credit_share": savingsBatchCreditShare,
            "batch_tokens": savingsBatchTokensSaved,
            "batch_seconds": savingsBatchSecondsSaved,
            "direct_ae_seconds": savingsDirectAESecondsSaved
        ]
    }

    private static func emptyNetSavings() -> [String: Any] {
        let emptyWindow: [String: Any] = [
            "calls": 0,
            "tokens_saved": 0,
            "tokens_spent": 0,
            "net_tokens": 0,
            "seconds_saved": 0.0,
            "seconds_spent": 0.0,
            "net_seconds": 0.0
        ]
        return [
            "day": emptyWindow,
            "week": emptyWindow,
            "month": emptyWindow,
            "model": savingsModelMeta()
        ]
    }

    private static func markLegacyNestedSavingsRows(_ rows: inout [SavingsRow], indicesBySession: [String: [Int]]) {
        // Exclude legacy v3.4.0 nested calls inside cu_script runs via timestamp overlap.
        for (_, idxs) in indicesBySession {
            for pos in 0..<idxs.count {
                let se = rows[idxs[pos]]
                guard se.toolAction == "cu_script" else { continue }
                var back = pos - 1
                while back >= 0 {
                    let j = idxs[back]
                    let je = rows[j]
                    if je.hasGapIsIdle {
                        if je.explicitInScript {
                            back -= 1
                            continue
                        } else {
                            break
                        }
                    }
                    let dtMs = se.ts.timeIntervalSince(je.ts) * 1000.0
                    if dtMs >= 0 && dtMs <= se.timingMs + 50.0 {
                        rows[j].isNested = true
                        back -= 1
                    } else {
                        break
                    }
                }
            }
        }
    }

    private static func finalizeNetSavings(rows: [SavingsRow], now: Date) -> [String: Any] {
        let windows: [(String, TimeInterval)] = [
            ("day", 86_400.0),
            ("week", 7.0 * 86_400.0),
            ("month", 30.0 * 86_400.0)
        ]

        var out: [String: Any] = ["model": savingsModelMeta()]
        for (name, secs) in windows {
            let cutoff = now.addingTimeInterval(-secs)
            var calls = 0
            var tokSaved = 0.0
            var tokSpent = 0.0
            var secSaved = 0.0
            var secSpent = 0.0

            for r in rows where r.ts >= cutoff && r.ts <= now {
                if r.isNested {
                    // Credit only successful nested script calls as avoided LLM round-trips.
                    if r.ok {
                        tokSaved += savingsBatchCreditShare * savingsBatchTokensSaved
                        secSaved += savingsBatchCreditShare * savingsBatchSecondsSaved
                    }
                    continue
                }
                calls += 1
                tokSpent += Double(r.respBytes) / savingsCharsPerToken
                secSpent += min(r.timingMs, savingsMaxCallMs) / 1000.0

                if r.ok {
                    if r.toolAction == "cu_observe"
                        || r.toolAction.hasPrefix("cu_observe.ax")
                        || r.toolAction == "cu_observe.search"
                        || r.toolAction == "cu_observe.expand_ref"
                        || r.toolAction == "cu_observe.inspect_ref"
                        || r.toolAction == "cu_observe.read_text_ref" {
                        tokSaved += savingsObsCreditShare * savingsObsTokensSaved
                        secSaved += savingsObsCreditShare * savingsObsSecondsSaved
                    }
                    if r.toolAction == "cu_chrome.fill_fields" || r.toolAction == "cu_run" {
                        tokSaved += savingsBatchCreditShare * savingsBatchTokensSaved
                        secSaved += savingsBatchCreditShare * savingsBatchSecondsSaved
                    }
                    if r.backend == "direct_ae" {
                        secSaved += savingsDirectAESecondsSaved
                    }
                }
            }

            let tokSavedInt = Int(tokSaved.rounded())
            let tokSpentInt = Int(tokSpent.rounded())
            let secSavedR = (secSaved * 10.0).rounded() / 10.0
            let secSpentR = (secSpent * 10.0).rounded() / 10.0
            out[name] = [
                "calls": calls,
                "tokens_saved": tokSavedInt,
                "tokens_spent": tokSpentInt,
                "net_tokens": tokSavedInt - tokSpentInt,
                "seconds_saved": secSavedR,
                "seconds_spent": secSpentR,
                "net_seconds": ((secSavedR - secSpentR) * 10.0).rounded() / 10.0
            ]
        }
        return out
    }

    /// Conservative, transparent net-savings calculation over rolling 24h / 7d / 30d windows.
    /// Caps individual call durations at `120s` so bad/hung outliers never distort time spent.
    public static func computeNetSavings(
        fromPath path: String = TelemetryStore.defaultEventsPath,
        now: Date = Date(),
        includeSelfCheck: Bool = false
    ) -> [String: Any] {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size <= 128 * 1024 * 1024 else {
            return emptyNetSavings()
        }

        let cacheKey = SavingsCacheKey(
            path: path,
            ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(st.st_size),
            includeSelfCheck: includeSelfCheck
        )
        if let cached = SavingsCache.shared.get(cacheKey) {
            return finalizeNetSavings(rows: cached, now: now)
        }

        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return emptyNetSavings()
        }

        var rows: [SavingsRow] = []
        var indicesBySession: [String: [Int]] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let obj = JSONCodec.parseObject(data),
                  (obj["event"] as? String) == "tool_call",
                  let props = obj["properties"] as? [String: Any],
                  let tsRaw = obj["ts"] as? String,
                  let dt = ISODateParser.shared.parse(tsRaw) else { continue }
            if !includeSelfCheck && ((props["source"] as? String)?.lowercased() == "self_check") { continue }
            let sid = (obj["session_id"] as? String) ?? "unknown"
            let ta = (props["tool_action"] as? String) ?? (props["tool"] as? String) ?? "unknown"
            let ok = (props["ok"] as? Bool) ?? true
            let rawTiming = (props["timing_ms"] as? NSNumber)?.doubleValue ?? 0
            let timingMs = rawTiming.isFinite ? max(0, rawTiming) : 0
            let respBytes = max(0, (props["response_bytes"] as? NSNumber)?.intValue ?? 0)
            let backend = props["backend"] as? String
            let inScript = (props["in_script"] as? Bool) == true
            let hasGapIsIdle = (props["gap_is_idle"] as? Bool) == true
            let idx = rows.count
            rows.append(SavingsRow(
                sid: sid,
                ts: dt,
                toolAction: ta,
                ok: ok,
                timingMs: timingMs,
                respBytes: respBytes,
                backend: backend,
                explicitInScript: inScript,
                hasGapIsIdle: hasGapIsIdle,
                isNested: inScript
            ))
            indicesBySession[sid, default: []].append(idx)
        }

        markLegacyNestedSavingsRows(&rows, indicesBySession: indicesBySession)
        SavingsCache.shared.set(cacheKey, rows: rows)
        return finalizeNetSavings(rows: rows, now: now)
    }

    /// Aggregate `events.jsonl` into PostHog-style KPIs, per-action percentiles, N-grams,
    /// error retry recovery, and ranked deterministic RL recommendations.
    public static func computeInsights(
        fromPath path: String = TelemetryStore.defaultEventsPath,
        sinceSeconds: TimeInterval? = nil,
        includeSelfCheck: Bool = false
    ) -> [String: Any] {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size <= 128 * 1024 * 1024,
              let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return [
                "ok": true,
                "source_path": path,
                "events_found": false,
                "kpis": [
                    "total_calls": 0,
                    "sessions": 0,
                    "ok_rate_pct": 0.0,
                    "p50_ms": 0.0,
                    "p90_ms": 0.0,
                    "total_exec_s": 0.0,
                    "total_queue_wait_s": 0.0,
                    "max_consec_eval": 0,
                    "eval_streak_calls": 0,
                    "retry_attempts": 0,
                    "retry_recovery_pct": 0.0
                ],
                "actions": [] as [[String: Any]],
                "ngrams": [] as [[String: Any]],
                "error_codes": [] as [[String: Any]],
                "recommendations": [] as [[String: Any]],
                "by_client": [] as [[String: Any]],
                "net_savings": emptyNetSavings()
            ]
        }

        let cutoff = sinceSeconds.map { Date().addingTimeInterval(-$0) }

        var sessions = Set<String>()
        var allTimings: [Double] = []
        var totalExecMs = 0.0
        var totalQueueMs = 0.0
        var totalCalls = 0
        var errCalls = 0
        var byAction: [String: ActionAgg] = [:]
        var byClient: [String: ClientAgg] = [:]
        var ngrams: [String: Int] = [:]
        var errCodes: [String: Int] = [:]
        var retryAttempts = 0
        var retrySuccesses = 0
        var osaSubprocessCalls = 0
        var directAECalls = 0
        var osaWorkerCalls = 0
        var slowOsaFallbackCalls = 0
        var evalRunBySession: [String: Int] = [:]
        var maxConsecEval = 0
        var evalStreakCalls = 0
        var nestedScriptCalls = 0
        var selfCheckExcluded = 0

        struct ParsedEvent {
            let sid: String
            let distinctId: String
            let ts: Date?
            let tool: String
            let toolAction: String
            let ok: Bool
            let timingMs: Double
            let queueMs: Double
            let respBytes: Int
            let backend: String?
            let errorCode: String?
            let prevTA: String?
            let retryOfError: Bool
            let explicitInScript: Bool
            let hasGapIsIdle: Bool
            var isNested: Bool
        }

        var parsedEvents: [ParsedEvent] = []
        var indicesBySession: [String: [Int]] = [:]
        var savingsRows: [SavingsRow] = []
        var savingsIndicesBySession: [String: [Int]] = [:]

        for line in raw.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let obj = JSONCodec.parseObject(data),
                  (obj["event"] as? String) == "tool_call",
                  let props = obj["properties"] as? [String: Any] else { continue }
            if !includeSelfCheck && ((props["source"] as? String)?.lowercased() == "self_check") {
                selfCheckExcluded += 1
                continue
            }
            let tsDate: Date? = (obj["ts"] as? String).flatMap { ISODateParser.shared.parse($0) }
            let sid = (obj["session_id"] as? String) ?? "unknown"
            let tool = (props["tool"] as? String) ?? "unknown"
            let ta = (props["tool_action"] as? String) ?? tool
            let ok = (props["ok"] as? Bool) ?? true
            let rawTiming = (props["timing_ms"] as? NSNumber)?.doubleValue ?? 0
            let timingMs = rawTiming.isFinite ? max(0, rawTiming) : 0
            let respBytes = (props["response_bytes"] as? NSNumber)?.intValue ?? 0
            let backend = props["backend"] as? String
            let explicitInScript = (props["in_script"] as? Bool) == true
            let hasGapIsIdle = (props["gap_is_idle"] as? Bool) == true

            if let dt = tsDate {
                let savIdx = savingsRows.count
                savingsRows.append(SavingsRow(
                    sid: sid,
                    ts: dt,
                    toolAction: ta,
                    ok: ok,
                    timingMs: timingMs,
                    respBytes: max(0, respBytes),
                    backend: backend,
                    explicitInScript: explicitInScript,
                    hasGapIsIdle: hasGapIsIdle,
                    isNested: explicitInScript
                ))
                savingsIndicesBySession[sid, default: []].append(savIdx)
            }

            if let cutoff {
                guard let dt = tsDate, dt >= cutoff else { continue }
            }
            let distinctId = (obj["distinct_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "local"
            let rawQueue = (props["queue_wait_ms"] as? NSNumber)?.doubleValue ?? 0
            let queueMs = rawQueue.isFinite ? max(0, rawQueue) : 0
            let ec = props["error_code"] as? String
            let prevTA = props["prev_tool_action"] as? String
            let retry = (props["retry_of_error"] as? Bool) == true

            let idx = parsedEvents.count
            parsedEvents.append(ParsedEvent(
                sid: sid,
                distinctId: distinctId,
                ts: tsDate,
                tool: tool,
                toolAction: ta,
                ok: ok,
                timingMs: timingMs,
                queueMs: queueMs,
                respBytes: respBytes,
                backend: backend,
                errorCode: ec,
                prevTA: prevTA,
                retryOfError: retry,
                explicitInScript: explicitInScript,
                hasGapIsIdle: hasGapIsIdle,
                isNested: explicitInScript
            ))
            indicesBySession[sid, default: []].append(idx)
        }

        // Detect legacy v3.4.0 nested events inside cu_script runs via timestamp overlap.
        for (_, idxs) in indicesBySession {
            for pos in 0..<idxs.count {
                let scriptIdx = idxs[pos]
                let se = parsedEvents[scriptIdx]
                guard se.toolAction == "cu_script", let tEnd = se.ts else { continue }
                var back = pos - 1
                while back >= 0 {
                    let j = idxs[back]
                    let je = parsedEvents[j]
                    if je.hasGapIsIdle {
                        if je.explicitInScript {
                            back -= 1
                            continue
                        } else {
                            break
                        }
                    }
                    guard let tJ = je.ts else { break }
                    let dtMs = tEnd.timeIntervalSince(tJ) * 1000.0
                    if dtMs >= 0 && dtMs <= se.timingMs + 50.0 {
                        parsedEvents[j].isNested = true
                        back -= 1
                    } else {
                        break
                    }
                }
            }
        }

        for ev in parsedEvents {
            sessions.insert(ev.sid)

            var agg = byAction[ev.toolAction] ?? ActionAgg()
            agg.count += 1
            if !ev.ok { agg.errCount += 1 }
            agg.timings.append(ev.timingMs)
            agg.queueWaits.append(ev.queueMs)
            agg.totalBytes += ev.respBytes
            if let b = ev.backend, !b.isEmpty {
                agg.backends[b, default: 0] += 1
                if b == "osascript" { osaSubprocessCalls += 1 }
                if b == "direct_ae" { directAECalls += 1 }
                if b == "osa_worker" {
                    osaWorkerCalls += 1
                    if ev.tool == "cu_chrome" && ev.timingMs >= 4500.0 {
                        slowOsaFallbackCalls += 1
                    }
                }
            }
            if let ec = ev.errorCode, !ec.isEmpty {
                agg.errorCodes[ec, default: 0] += 1
                errCodes[ec, default: 0] += 1
            }
            byAction[ev.toolAction] = agg

            if ev.isNested {
                nestedScriptCalls += 1
                continue
            }

            totalCalls += 1
            if !ev.ok { errCalls += 1 }
            totalExecMs += ev.timingMs
            totalQueueMs += ev.queueMs
            allTimings.append(ev.timingMs)

            if let prev = ev.prevTA, !prev.isEmpty {
                ngrams["\(prev) -> \(ev.toolAction)", default: 0] += 1
            }
            if ev.retryOfError {
                retryAttempts += 1
                if ev.ok { retrySuccesses += 1 }
            }

            if ev.toolAction == "cu_chrome.eval" {
                let run = (evalRunBySession[ev.sid] ?? 0) + 1
                evalRunBySession[ev.sid] = run
                if run > maxConsecEval { maxConsecEval = run }
            } else {
                let run = evalRunBySession[ev.sid] ?? 0
                if run >= 3 { evalStreakCalls += run }
                evalRunBySession[ev.sid] = 0
            }

            var cagg = byClient[ev.distinctId] ?? ClientAgg()
            cagg.calls += 1
            if !ev.ok { cagg.errCount += 1 }
            cagg.timings.append(ev.timingMs)
            if ev.toolAction == "cu_chrome.eval" {
                cagg.evalRunBySession[ev.sid] = (cagg.evalRunBySession[ev.sid] ?? 0) + 1
            } else {
                let crun = cagg.evalRunBySession[ev.sid] ?? 0
                if crun >= 3 { cagg.evalStreakCalls += crun }
                cagg.evalRunBySession[ev.sid] = 0
            }
            byClient[ev.distinctId] = cagg
        }
        for (_, run) in evalRunBySession where run >= 3 {
            evalStreakCalls += run
        }
        for (cid, var cagg) in byClient {
            for (_, crun) in cagg.evalRunBySession where crun >= 3 {
                cagg.evalStreakCalls += crun
            }
            byClient[cid] = cagg
        }

        let actionsList: [[String: Any]] = byAction
            .sorted { $0.value.count > $1.value.count }
            .map { (ta, a) in
                let errRate = a.count > 0 ? round2(100.0 * Double(a.errCount) / Double(a.count)) : 0
                let avgBytes = a.count > 0 ? a.totalBytes / a.count : 0
                return [
                    "tool_action": ta,
                    "count": a.count,
                    "err_count": a.errCount,
                    "err_rate_pct": errRate,
                    "p50_ms": round2(percentile(a.timings, 50)),
                    "p90_ms": round2(percentile(a.timings, 90)),
                    "max_ms": round2(a.timings.max() ?? 0),
                    "queue_wait_p50_ms": round2(percentile(a.queueWaits, 50)),
                    "avg_bytes": avgBytes,
                    "backends": a.backends,
                    "error_codes": a.errorCodes
                ]
            }

        let ngramList: [[String: Any]] = ngrams
            .sorted { $0.value > $1.value }
            .prefix(15)
            .map { ["transition": $0.key, "count": $0.value] }

        let errCodeList: [[String: Any]] = errCodes
            .sorted { $0.value > $1.value }
            .prefix(15)
            .map { ["error_code": $0.key, "count": $0.value] }

        var recs: [[String: Any]] = []
        for row in actionsList {
            let ta = (row["tool_action"] as? String) ?? ""
            let n = (row["count"] as? Int) ?? 0
            let p50 = (row["p50_ms"] as? Double) ?? 0
            let errRate = (row["err_rate_pct"] as? Double) ?? 0
            let errCnt = (row["err_count"] as? Int) ?? 0
            let qP50 = (row["queue_wait_p50_ms"] as? Double) ?? 0
            let avgBytes = (row["avg_bytes"] as? Int) ?? 0

            if p50 > 300 && n >= 3 && ta != "cu_script" {
                recs.append([
                    "id": "slow_\(ta.replacingOccurrences(of: ".", with: "_"))",
                    "severity": p50 >= 800 ? "high" : "medium",
                    "category": "latency",
                    "impact_score": Int((p50 * Double(n) / 1000.0).rounded()),
                    "title": "Speed up \(ta) (p50 \(Int(p50.rounded())) ms)",
                    "evidence": "\(n) calls, p50=\(p50) ms, p90=\(row["p90_ms"] ?? 0) ms",
                    "suggested_fix": "Inspect phases_ms breakdown (queue_wait / modal_check / osa_exec) or batch sequential calls in cu_script."
                ])
            }
            if errRate >= 5.0 && n >= 5 {
                recs.append([
                    "id": "flaky_\(ta.replacingOccurrences(of: ".", with: "_"))",
                    "severity": errRate >= 15.0 ? "high" : "medium",
                    "category": "reliability",
                    "impact_score": errCnt * 10,
                    "title": "Fix reliability of \(ta) (\(errRate)% error rate)",
                    "evidence": "\(errCnt)/\(n) calls failed; codes=\(row["error_codes"] ?? [:])",
                    "suggested_fix": "Add targeted pre-flight validation or actionable candidate hints for the top error code."
                ])
            }
            if qP50 > 150 && n >= 3 {
                recs.append([
                    "id": "queue_\(ta.replacingOccurrences(of: ".", with: "_"))",
                    "severity": "medium",
                    "category": "contention",
                    "impact_score": Int((qP50 * Double(n) / 1000.0).rounded()),
                    "title": "Reduce mutationGate contention on \(ta) (queue p50 \(Int(qP50.rounded())) ms)",
                    "evidence": "\(n) calls waited p50=\(qP50) ms behind mutationGate",
                    "suggested_fix": "Batch parallel Chrome form writes via cu_chrome(action:'fill_fields') or group steps inside cu_script."
                ])
            }
            if avgBytes > 4096 && n >= 5 {
                recs.append([
                    "id": "bloat_\(ta.replacingOccurrences(of: ".", with: "_"))",
                    "severity": "low",
                    "category": "tokens",
                    "impact_score": (avgBytes * n) / 1024,
                    "title": "Trim payload size on \(ta) (avg \(avgBytes) B)",
                    "evidence": "\(n) calls returned avg \(avgBytes) bytes",
                    "suggested_fix": "Use compact:true / delta:true on dom_snapshot or retained AX reads (search/expand_ref)."
                ])
            }
        }
        if maxConsecEval >= 4 {
            recs.append([
                "id": "eval_streaks",
                "severity": "high",
                "category": "agent_batching",
                "impact_score": evalStreakCalls * 5,
                "title": "Collapse cu_chrome.eval streaks into cu_script (max streak \(maxConsecEval))",
                "evidence": "\(evalStreakCalls) calls occurred inside consecutive eval streaks (>=3)",
                "suggested_fix": "Combine >=3 sequential DOM reads/checks into one invoked IIFE or cu_script to eliminate ~5s/turn LLM overhead."
            ])
        }
        if osaSubprocessCalls > 0 {
            recs.append([
                "id": "osa_fallback",
                "severity": "high",
                "category": "backend",
                "impact_score": osaSubprocessCalls * 8,
                "title": "Eliminate /usr/bin/osascript subprocess fallbacks (\(osaSubprocessCalls) calls)",
                "evidence": "\(osaSubprocessCalls) Chrome calls fell back from warm --osa-worker to subprocess osascript",
                "suggested_fix": "Inspect worker stderr / compilation failures and keep TANDEM_OSA_MODE=inproc."
            ])
        }
        if slowOsaFallbackCalls > 0 {
            recs.append([
                "id": "slow_osa_fallback",
                "severity": "high",
                "category": "backend",
                "impact_score": slowOsaFallbackCalls * 25,
                "title": "Investigate \(slowOsaFallbackCalls) slow osa_worker fallback calls (>=4.5s)",
                "evidence": "\(slowOsaFallbackCalls) cu_chrome calls ran on osa_worker and took >=4500 ms",
                "suggested_fix": "Check direct_ae cache misses or Apple Event timeout races before falling back to osa_worker."
            ])
        }

        recs.sort { (($0["impact_score"] as? Int) ?? 0) > (($1["impact_score"] as? Int) ?? 0) }

        let okRate = totalCalls > 0 ? round2(100.0 * Double(totalCalls - errCalls) / Double(totalCalls)) : 0.0
        let retryPct = retryAttempts > 0 ? round2(100.0 * Double(retrySuccesses) / Double(retryAttempts)) : 0.0
        let directAETotal = directAECalls + osaWorkerCalls + osaSubprocessCalls
        let directAEPct = directAETotal > 0 ? round2(100.0 * Double(directAECalls) / Double(directAETotal)) : 0.0

        let clientList: [[String: Any]] = byClient
            .sorted { $0.value.calls > $1.value.calls }
            .map { (cid, c) in
                let okR = c.calls > 0 ? round2(100.0 * Double(c.calls - c.errCount) / Double(c.calls)) : 0.0
                return [
                    "client": cid,
                    "calls": c.calls,
                    "ok_rate_pct": okR,
                    "p50_ms": round2(percentile(c.timings, 50)),
                    "eval_streak_calls": c.evalStreakCalls
                ]
            }

        markLegacyNestedSavingsRows(&savingsRows, indicesBySession: savingsIndicesBySession)
        let cacheKey = SavingsCacheKey(
            path: path,
            ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(st.st_size),
            includeSelfCheck: includeSelfCheck
        )
        SavingsCache.shared.set(cacheKey, rows: savingsRows)
        let netSavings = finalizeNetSavings(rows: savingsRows, now: Date())

        return [
            "ok": true,
            "source_path": path,
            "events_found": true,
            "self_check_excluded": selfCheckExcluded,
            "kpis": [
                "total_calls": totalCalls,
                "sessions": sessions.count,
                "ok_rate_pct": okRate,
                "p50_ms": round2(percentile(allTimings, 50)),
                "p90_ms": round2(percentile(allTimings, 90)),
                "total_exec_s": round2(totalExecMs / 1000.0),
                "total_queue_wait_s": round2(totalQueueMs / 1000.0),
                "max_consec_eval": maxConsecEval,
                "eval_streak_calls": evalStreakCalls,
                "retry_attempts": retryAttempts,
                "retry_recovery_pct": retryPct,
                "osa_subprocess_calls": osaSubprocessCalls,
                "direct_ae_calls": directAECalls,
                "osa_worker_calls": osaWorkerCalls,
                "direct_ae_pct": directAEPct,
                "slow_osa_fallback_calls": slowOsaFallbackCalls,
                "nested_script_calls": nestedScriptCalls
            ],
            "actions": actionsList,
            "ngrams": ngramList,
            "error_codes": errCodeList,
            "recommendations": recs,
            "by_client": clientList,
            "net_savings": netSavings
        ]
    }

    /// Format `computeInsights` output as a concise terminal PostHog report.
    public static func formatInsightsReport(_ insights: [String: Any]) -> String {
        let kpis = (insights["kpis"] as? [String: Any]) ?? [:]
        let total = (kpis["total_calls"] as? Int) ?? 0
        if total == 0 {
            return "Tandem PostHog Insights\nNo telemetry events recorded yet at \(insights["source_path"] ?? defaultEventsPath).\nUse Tandem tools or run `tandem --cli dashboard --sync` to backfill transcript history."
        }
        var lines: [String] = []
        lines.append("Tandem PostHog Insights (\(insights["source_path"] ?? ""))")
        lines.append("  calls=\(total) (nested_in_script=\(kpis["nested_script_calls"] ?? 0)) sessions=\(kpis["sessions"] ?? 0) ok=\(kpis["ok_rate_pct"] ?? 0)% p50=\(kpis["p50_ms"] ?? 0)ms p90=\(kpis["p90_ms"] ?? 0)ms exec=\(kpis["total_exec_s"] ?? 0)s queue=\(kpis["total_queue_wait_s"] ?? 0)s")
        lines.append("  max_eval_streak=\(kpis["max_consec_eval"] ?? 0) streak_calls=\(kpis["eval_streak_calls"] ?? 0) retry_recovery=\(kpis["retry_recovery_pct"] ?? 0)% (\(kpis["retry_attempts"] ?? 0) attempts) osa_fallbacks=\(kpis["osa_subprocess_calls"] ?? 0) direct_ae=\(kpis["direct_ae_pct"] ?? 0)% slow_fallbacks=\(kpis["slow_osa_fallback_calls"] ?? 0)")

        if let actions = insights["actions"] as? [[String: Any]], !actions.isEmpty {
            lines.append("\nTop tool.actions:")
            for row in actions.prefix(15) {
                let ta = String(describing: row["tool_action"] ?? "").padding(toLength: 26, withPad: " ", startingAt: 0)
                let cnt = row["count"] ?? 0
                let err = row["err_rate_pct"] ?? 0
                let p50 = row["p50_ms"] ?? 0
                let p90 = row["p90_ms"] ?? 0
                let qp50 = row["queue_wait_p50_ms"] ?? 0
                let ab = row["avg_bytes"] ?? 0
                lines.append("  \(ta) n=\(cnt) err=\(err)% p50=\(p50)ms p90=\(p90)ms q=\(qp50)ms avg=\(ab)B")
            }
        }
        if let ngrams = insights["ngrams"] as? [[String: Any]], !ngrams.isEmpty {
            lines.append("\nTop transitions:")
            for g in ngrams.prefix(6) {
                lines.append("  [\(g["count"] ?? 0)x] \(g["transition"] ?? "")")
            }
        }
        if let recs = insights["recommendations"] as? [[String: Any]], !recs.isEmpty {
            lines.append("\nRL recommendations (ranked):")
            for r in recs.prefix(8) {
                let sev = String(describing: r["severity"] ?? "").uppercased()
                lines.append("  [\(sev) score=\(r["impact_score"] ?? 0)] \(r["title"] ?? "") — \(r["suggested_fix"] ?? "")")
            }
        }
        if let ns = insights["net_savings"] as? [String: Any] {
            var parts: [String] = []
            for (label, key) in [("24h", "day"), ("7d", "week"), ("30d", "month")] {
                if let w = ns[key] as? [String: Any] {
                    let netSec = (w["net_seconds"] as? NSNumber)?.doubleValue ?? 0
                    let netTok = (w["net_tokens"] as? NSNumber)?.intValue ?? 0
                    let secSign = netSec >= 0 ? "+" : ""
                    let tokSign = netTok >= 0 ? "+" : ""
                    let secStr = abs(netSec) >= 60 ? String(format: "%@%.1fm", secSign, netSec / 60.0) : String(format: "%@%.1fs", secSign, netSec)
                    let tokStr = abs(netTok) >= 1000 ? String(format: "%@%.1fk", tokSign, Double(netTok) / 1000.0) : "\(tokSign)\(netTok)"
                    parts.append("\(label): \(secStr), \(tokStr) tok")
                }
            }
            if !parts.isEmpty {
                lines.append("\nNet savings (conservative): " + parts.joined(separator: " · "))
            }
        }
        if let clients = insights["by_client"] as? [[String: Any]], !clients.isEmpty {
            lines.append("\nBy client:")
            for c in clients.prefix(8) {
                let name = String(describing: c["client"] ?? "local").padding(toLength: 16, withPad: " ", startingAt: 0)
                lines.append("  \(name) n=\(c["calls"] ?? 0) ok=\(c["ok_rate_pct"] ?? 0)% p50=\(c["p50_ms"] ?? 0)ms streak_calls=\(c["eval_streak_calls"] ?? 0)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

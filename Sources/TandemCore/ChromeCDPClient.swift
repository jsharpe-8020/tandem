import CTandemFast
import Foundation
import Darwin

/// Thread-safe bounded ring buffer capturing passive console/network errors from CDP.
/// Enforces max entry count, string truncation, and strips all headers/cookies/tokens.
public final class CDPErrorRingBuffer: @unchecked Sendable {
    public let capacity: Int
    public let maxStringLength: Int
    private let lock = NSLock()
    private var entries: [[String: Any]] = []

    public init(capacity: Int = 50, maxStringLength: Int = 500) {
        self.capacity = max(1, capacity)
        self.maxStringLength = max(32, maxStringLength)
    }

    public func append(_ raw: [String: Any]) {
        var sanitized: [String: Any] = [:]
        for (k, v) in raw {
            let lower = k.lowercased()
            if lower.contains("cookie") || lower.contains("authorization") || lower.contains("token") || lower.contains("header") || lower.contains("secret") || lower.contains("password") {
                continue
            }
            if let s = v as? String {
                if s.count > maxStringLength {
                    sanitized[k] = String(s.prefix(maxStringLength)) + "…"
                } else {
                    sanitized[k] = s
                }
            } else if v is Int || v is Double || v is Bool {
                sanitized[k] = v
            }
        }
        lock.lock()
        entries.append(sanitized)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        lock.unlock()
    }

    public func snapshot() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Thread-safe tracker for in-flight CDP network requests enabling deterministic network-idle waits.
public final class CDPNetworkTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: [String: CFAbsoluteTime] = [:]
    private var lastActivityTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    public init() {}

    public func onRequestStarted(requestId: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard !requestId.isEmpty else { return }
        lock.lock()
        inFlight[requestId] = now
        lastActivityTime = now
        lock.unlock()
    }

    public func onRequestEnded(requestId: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard !requestId.isEmpty else { return }
        lock.lock()
        inFlight.removeValue(forKey: requestId)
        lastActivityTime = now
        lock.unlock()
    }

    private func pruneLocked(now: CFAbsoluteTime, staleThresholdSec: Double) {
        if inFlight.isEmpty { return }
        let cutoff = now - staleThresholdSec
        inFlight = inFlight.filter { $0.value >= cutoff }
    }

    public func inFlightCount(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(), staleThresholdSec: Double = 30.0) -> Int {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now, staleThresholdSec: staleThresholdSec)
        return inFlight.count
    }

    public func idleDurationMs(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(), staleThresholdSec: Double = 30.0) -> Double {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now, staleThresholdSec: staleThresholdSec)
        if !inFlight.isEmpty { return 0 }
        return max(0, (now - lastActivityTime) * 1000.0)
    }
}

/// Zero-dependency persistent Chrome DevTools Protocol (CDP) WebSocket client.
/// Strictly loopback-only (`isCDPLoopbackHost`) on BOTH HTTP discovery and WebSocket URLs.
/// Pools one live WebSocket per targetId with passive console/network error ring buffers.
public final class ChromeCDPClient: @unchecked Sendable {
    public struct TargetInfo: Sendable {
        public let id: String
        public let url: String
        public let title: String
        public let wsURL: String

        public init(id: String, url: String, title: String, wsURL: String) {
            self.id = id
            self.url = url
            self.title = title
            self.wsURL = wsURL
        }
    }

    private final class Connection {
        let targetId: String
        let wsURL: URL
        let task: URLSessionWebSocketTask?
        let cppHandle: UnsafeMutableRawPointer?
        let isCpp: Bool
        let lock = NSLock()
        var nextId: Int = 1
        var pending: [Int: (sem: DispatchSemaphore, response: [String: Any]?)] = [:]
        var closed = false
        var domainsEnabled = false
        let consoleErrors = CDPErrorRingBuffer(capacity: 50, maxStringLength: 500)
        let networkErrors = CDPErrorRingBuffer(capacity: 50, maxStringLength: 500)
        let networkResponses = CDPErrorRingBuffer(capacity: 64, maxStringLength: 500)
        let networkTracker = CDPNetworkTracker()
        var requestActionMeta: [String: (seq: Int, action: String, method: String)] = [:]
        var requestActionOrder: [String] = []
        var downloadByGuid: [String: [String: Any]] = [:]
        var downloadOrder: [String] = []

        init(targetId: String, wsURL: URL, task: URLSessionWebSocketTask?, cppHandle: UnsafeMutableRawPointer? = nil) {
            self.targetId = targetId
            self.wsURL = wsURL
            self.task = task
            self.cppHandle = cppHandle
            self.isCpp = (cppHandle != nil)
        }
    }

    public var useFastCppWS: Bool = (ProcessInfo.processInfo.environment["TANDEM_CDP_WS"]?.lowercased() != "swift")
    private var _lastTransportMs: Double = 0
    private var _lastParseMs: Double = 0
    private var _lastWSBackend: String = "cdp_cpp"

    public var lastTransportMs: Double { poolLock.lock(); defer { poolLock.unlock() }; return _lastTransportMs }
    public var lastParseMs: Double { poolLock.lock(); defer { poolLock.unlock() }; return _lastParseMs }
    public var lastWSBackend: String { poolLock.lock(); defer { poolLock.unlock() }; return _lastWSBackend }

    public static var defaultPort: Int {
        if let raw = TandemEnv.get("TANDEM_CDP_PORT", legacy: "AGY_CU_CDP_PORT"),
           let p = Int(raw), (1...65535).contains(p) {
            return p
        }
        return 9222
    }

    public static var isEnabled: Bool {
        TandemEnv.get("TANDEM_CDP_ENABLE", legacy: "AGY_CU_CDP_ENABLE") != "0"
    }

    private let poolLock = NSLock()
    private var connections: [String: Connection] = [:]
    private let session: URLSession
    private var reachableCache: (port: Int, reachable: Bool, checkedAt: CFAbsoluteTime)?
    private var actionSeq: Int = 0
    private var currentActionName: String = ""

    @discardableResult
    public func beginAction(_ action: String) -> Int {
        poolLock.lock()
        defer { poolLock.unlock() }
        actionSeq += 1
        currentActionName = action
        return actionSeq
    }

    public func currentActionSeq() -> Int {
        poolLock.lock()
        defer { poolLock.unlock() }
        return actionSeq
    }

    private func currentActionSnapshot() -> (seq: Int, action: String) {
        poolLock.lock()
        defer { poolLock.unlock() }
        return (actionSeq, currentActionName)
    }

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 30.0
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        disconnectAll()
        session.invalidateAndCancel()
    }

    /// Strictly validate that a CDP WebSocket URL is loopback-only (`ws://127.0.0.1|localhost|::1:...`).
    public static func validateLoopbackWebSocketURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        return url
    }

    /// Negative-cached loopback reachability probe (2s TTL) so non-CDP Chrome pays 0.00ms.
    public func isEndpointReachable(port: Int = ChromeCDPClient.defaultPort) -> Bool {
        guard Self.isEnabled else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        poolLock.lock()
        if let c = reachableCache, c.port == port, (now - c.checkedAt) < 2.0 {
            poolLock.unlock()
            return c.reachable
        }
        poolLock.unlock()

        let ok = listTargets(port: port, timeoutSec: 0.25) != nil
        poolLock.lock()
        reachableCache = (port: port, reachable: ok, checkedAt: now)
        poolLock.unlock()
        return ok
    }

    /// Discover open page targets from loopback `http://127.0.0.1:<port>/json/list`.
    public func listTargets(port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 0.8) -> [TargetInfo]? {
        guard Self.isEnabled,
              let url = URL(string: "http://127.0.0.1:\(port)/json/list"),
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeoutSec

        let sem = DispatchSemaphore(value: 0)
        let resLock = NSLock()
        var out: [TargetInfo]?

        session.dataTask(with: req) { data, response, error in
            defer { sem.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let rawArr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                return
            }
            var targets: [TargetInfo] = []
            for item in rawArr {
                guard (item["type"] as? String) == "page",
                      let id = item["id"] as? String, !id.isEmpty,
                      let wsRaw = item["webSocketDebuggerUrl"] as? String,
                      Self.validateLoopbackWebSocketURL(wsRaw) != nil else {
                    continue
                }
                targets.append(TargetInfo(
                    id: id,
                    url: item["url"] as? String ?? "",
                    title: item["title"] as? String ?? "",
                    wsURL: wsRaw
                ))
            }
            resLock.lock()
            out = targets
            resLock.unlock()
        }.resume()

        if sem.wait(timeout: .now() + timeoutSec + 0.2) == .timedOut {
            return nil
        }
        resLock.lock()
        defer { resLock.unlock() }
        return out
    }

    public func evaluate(target: TargetInfo, expression: String, timeoutSec: Double = 5.0) -> (ok: Bool, value: Any?, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, nil, "CDP WebSocket connection unavailable")
        }
        ensurePassiveDomains(conn)
        guard let resp = send(conn, method: "Runtime.evaluate", params: [
            "expression": expression,
            "returnByValue": true,
            "awaitPromise": false
        ], timeoutSec: timeoutSec) else {
            return (false, nil, "CDP Runtime.evaluate timed out or failed")
        }
        if let err = resp["error"] as? [String: Any] {
            return (false, nil, err["message"] as? String ?? "CDP error")
        }
        guard let result = resp["result"] as? [String: Any] else {
            return (false, nil, "Missing CDP result payload")
        }
        if let exc = result["exceptionDetails"] as? [String: Any] {
            let text = exc["text"] as? String ?? "JS exception"
            let desc = (exc["exception"] as? [String: Any])?["description"] as? String
            return (false, nil, desc ?? text)
        }
        let remoteObj = result["result"] as? [String: Any]
        return (true, remoteObj?["value"], nil)
    }

    public func navigate(target: TargetInfo, url: String, timeoutSec: Double = 5.0) -> Bool {
        guard let conn = getOrCreateConnection(target: target) else { return false }
        ensurePassiveDomains(conn)
        guard let resp = send(conn, method: "Page.navigate", params: ["url": url], timeoutSec: timeoutSec),
              resp["error"] == nil else {
            return false
        }
        return true
    }

    public func setFileInputFiles(target: TargetInfo, selector: String, filePath: String, timeoutSec: Double = 5.0) -> (ok: Bool, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, "CDP WebSocket unavailable")
        }
        guard let docResp = send(conn, method: "DOM.getDocument", params: ["depth": 1, "pierce": true], timeoutSec: timeoutSec),
              let docResult = docResp["result"] as? [String: Any],
              let root = docResult["root"] as? [String: Any],
              let rootId = root["nodeId"] as? Int else {
            return (false, "DOM.getDocument failed")
        }
        guard let qResp = send(conn, method: "DOM.querySelector", params: ["nodeId": rootId, "selector": selector], timeoutSec: timeoutSec),
              let qResult = qResp["result"] as? [String: Any],
              let nodeId = qResult["nodeId"] as? Int, nodeId > 0 else {
            return (false, "Selector '\(selector)' not found via CDP")
        }
        guard let setResp = send(conn, method: "DOM.setFileInputFiles", params: ["nodeId": nodeId, "files": [filePath]], timeoutSec: timeoutSec) else {
            return (false, "DOM.setFileInputFiles timed out or failed")
        }
        if setResp["error"] != nil {
            let msg = setRespError(setResp) ?? "DOM.setFileInputFiles failed"
            return (false, msg)
        }
        return (true, nil)
    }

    public func createTarget(url: String, port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 3.0) -> TargetInfo? {
        guard let encoded = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let reqURL = URL(string: "http://127.0.0.1:\(port)/json/new?\(encoded)"),
              let host = reqURL.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        var req = URLRequest(url: reqURL)
        req.httpMethod = "PUT"
        req.timeoutInterval = timeoutSec

        let sem = DispatchSemaphore(value: 0)
        let resLock = NSLock()
        var out: TargetInfo?
        session.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            guard err == nil,
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data,
                  let item = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = item["id"] as? String,
                  let wsRaw = item["webSocketDebuggerUrl"] as? String,
                  Self.validateLoopbackWebSocketURL(wsRaw) != nil else {
                return
            }
            resLock.lock()
            out = TargetInfo(id: id, url: item["url"] as? String ?? url, title: item["title"] as? String ?? "", wsURL: wsRaw)
            resLock.unlock()
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.2)
        resLock.lock()
        defer { resLock.unlock() }
        return out
    }

    public func closeTarget(targetId: String, port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 2.0) -> Bool {
        guard ChromeBridge.isValidCDPTargetId(targetId) else {
            return false
        }
        disconnect(targetId: targetId)
        guard let reqURL = URL(string: "http://127.0.0.1:\(port)/json/close/\(targetId)"),
              let host = reqURL.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return false
        }
        var req = URLRequest(url: reqURL)
        req.timeoutInterval = timeoutSec
        let sem = DispatchSemaphore(value: 0)
        let okLock = NSLock()
        var ok = false
        session.dataTask(with: req) { _, resp, err in
            defer { sem.signal() }
            if err == nil, let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                okLock.lock()
                ok = true
                okLock.unlock()
            }
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.2)
        okLock.lock()
        defer { okLock.unlock() }
        return ok
    }

    public func consoleErrors(for target: TargetInfo) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        return conn.consoleErrors.snapshot()
    }

    public func networkErrors(for target: TargetInfo) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        return conn.networkErrors.snapshot()
    }

    public func waitForNetworkIdle(target: TargetInfo, idleMs: Double = 300.0, timeoutMs: Double = 5000.0) -> Bool {
        guard let conn = getOrCreateConnection(target: target) else { return false }
        ensurePassiveDomains(conn)
        let deadline = CFAbsoluteTimeGetCurrent() + max(0.05, timeoutMs / 1000.0)
        while CFAbsoluteTimeGetCurrent() < deadline {
            if conn.networkTracker.idleDurationMs() >= idleMs {
                return true
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return conn.networkTracker.idleDurationMs() >= idleMs
    }

    public func recentNetworkResponses(for target: TargetInfo, urlContains: String? = nil, sinceActionSeq: Int? = nil) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        var snap = conn.networkResponses.snapshot()
        if let minSeq = sinceActionSeq {
            snap = snap.filter { (($0["action_seq"] as? Int) ?? 0) >= minSeq }
        }
        guard let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !needle.isEmpty else {
            return snap
        }
        return snap.filter { (($0["url"] as? String) ?? "").lowercased().contains(needle) }
    }

    public func recentDownloads(for target: TargetInfo) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        conn.lock.lock()
        defer { conn.lock.unlock() }
        return conn.downloadOrder.compactMap { conn.downloadByGuid[$0] }
    }

    public func enableDownloadBehavior(target: TargetInfo, downloadDir: String, timeoutSec: Double = 3.0) -> (ok: Bool, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, "CDP WebSocket unavailable")
        }
        ensurePassiveDomains(conn)
        let params: [String: Any] = [
            "behavior": "allowAndName",
            "downloadPath": downloadDir,
            "eventsEnabled": true
        ]
        guard let resp = send(conn, method: "Browser.setDownloadBehavior", params: params, timeoutSec: timeoutSec) else {
            return (false, "Browser.setDownloadBehavior timed out")
        }
        if let err = setRespError(resp) {
            return (false, err)
        }
        return (true, nil)
    }

    public static func filterNetworkResponses(_ entries: [[String: Any]], urlContains: String? = nil, sinceActionSeq: Int? = nil) -> [[String: Any]] {
        var out = entries
        if let minSeq = sinceActionSeq {
            out = out.filter { (($0["action_seq"] as? Int) ?? 0) >= minSeq }
        }
        guard let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !needle.isEmpty else {
            return out
        }
        return out.filter { (($0["url"] as? String) ?? "").lowercased().contains(needle) }
    }

    public func getResponseBody(target: TargetInfo, requestId: String, timeoutSec: Double = 5.0) -> (ok: Bool, body: String?, base64Encoded: Bool, errorMessage: String?) {
        guard !requestId.isEmpty else { return (false, nil, false, "Empty requestId") }
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, nil, false, "CDP WebSocket unavailable")
        }
        ensurePassiveDomains(conn)
        guard let resp = send(conn, method: "Network.getResponseBody", params: ["requestId": requestId], timeoutSec: timeoutSec) else {
            return (false, nil, false, "Network.getResponseBody timed out")
        }
        if let err = setRespError(resp) {
            return (false, nil, false, err)
        }
        let res = resp["result"] as? [String: Any] ?? [:]
        return (true, res["body"] as? String, (res["base64Encoded"] as? Bool) ?? false, nil)
    }

    public func getFullAXTree(target: TargetInfo, depth: Int? = nil, timeoutSec: Double = 5.0) -> (ok: Bool, nodes: [[String: Any]], errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, [], "CDP WebSocket unavailable")
        }
        ensurePassiveDomains(conn)
        var params: [String: Any] = [:]
        if let depth, depth > 0 { params["depth"] = depth }
        guard let resp = send(conn, method: "Accessibility.getFullAXTree", params: params, timeoutSec: timeoutSec) else {
            return (false, [], "Accessibility.getFullAXTree timed out")
        }
        if let err = setRespError(resp) {
            return (false, [], err)
        }
        let nodes = (resp["result"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        return (true, nodes, nil)
    }

    public func addScriptToEvaluateOnNewDocument(target: TargetInfo, source: String, timeoutSec: Double = 5.0) -> (ok: Bool, identifier: String?, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, nil, "CDP WebSocket unavailable")
        }
        guard let resp = send(conn, method: "Page.addScriptToEvaluateOnNewDocument", params: ["source": source], timeoutSec: timeoutSec) else {
            return (false, nil, "Page.addScriptToEvaluateOnNewDocument timed out")
        }
        if let err = setRespError(resp) {
            return (false, nil, err)
        }
        let ident = (resp["result"] as? [String: Any])?["identifier"] as? String
        return (true, ident, nil)
    }

    public func disconnect(targetId: String) {
        poolLock.lock()
        let conn = connections.removeValue(forKey: targetId)
        poolLock.unlock()
        if let conn {
            closeConnection(conn)
        }
    }

    public func disconnectAll() {
        poolLock.lock()
        let all = Array(connections.values)
        connections.removeAll()
        poolLock.unlock()
        for conn in all {
            closeConnection(conn)
        }
    }

    // MARK: - Internal WebSocket Pooling

    private func setRespError(_ resp: [String: Any]?) -> String? {
        (resp?["error"] as? [String: Any])?["message"] as? String
    }

    private func getOrCreateConnection(target: TargetInfo) -> Connection? {
        guard let wsURL = Self.validateLoopbackWebSocketURL(target.wsURL) else {
            return nil
        }
        poolLock.lock()
        if let existing = connections[target.id] {
            existing.lock.lock()
            let alive = !existing.closed
            existing.lock.unlock()
            if alive {
                poolLock.unlock()
                return existing
            }
            connections.removeValue(forKey: target.id)
        }
        poolLock.unlock()
        if useFastCppWS,
           let host = wsURL.host,
           let port = wsURL.port {
            let path = wsURL.path.isEmpty ? "/" : wsURL.path + (wsURL.query.map { "?\($0)" } ?? "")
            var handle: UnsafeMutableRawPointer?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = host.withCString { hPtr in
                path.withCString { pPtr in
                    tandem_cdp_ws_open(hPtr, Int32(port), pPtr, 2500, &handle, &errPtr)
                }
            }
            if let errPtr { tandem_fast_free(errPtr) }
            if rc == 0, let handle {
                let conn = Connection(targetId: target.id, wsURL: wsURL, task: nil, cppHandle: handle)
                poolLock.lock()
                connections[target.id] = conn
                _lastWSBackend = "cdp_cpp"
                poolLock.unlock()
                startCppReceiveLoop(conn)
                return conn
            }
        }
        let task = session.webSocketTask(with: wsURL)
        let conn = Connection(targetId: target.id, wsURL: wsURL, task: task, cppHandle: nil)
        poolLock.lock()
        connections[target.id] = conn
        _lastWSBackend = "cdp_swift"
        poolLock.unlock()

        task.resume()
        receiveLoop(conn)
        return conn
    }

    private func ensurePassiveDomains(_ conn: Connection) {
        conn.lock.lock()
        if conn.domainsEnabled {
            conn.lock.unlock()
            return
        }
        conn.domainsEnabled = true
        conn.lock.unlock()

        _ = send(conn, method: "Runtime.enable", params: [:], timeoutSec: 1.5)
        _ = send(conn, method: "Network.enable", params: [:], timeoutSec: 1.5)
    }

    private func send(_ conn: Connection, method: String, params: [String: Any], timeoutSec: Double) -> [String: Any]? {
        let sem = DispatchSemaphore(value: 0)
        conn.lock.lock()
        if conn.closed {
            conn.lock.unlock()
            return nil
        }
        let reqId = conn.nextId
        conn.nextId += 1
        conn.pending[reqId] = (sem: sem, response: nil)
        conn.lock.unlock()

        let payload: [String: Any] = ["id": reqId, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            conn.lock.lock()
            conn.pending.removeValue(forKey: reqId)
            conn.lock.unlock()
            return nil
        }

        let tSend = CFAbsoluteTimeGetCurrent()
        if conn.isCpp, let handle = conn.cppHandle {
            let rc = text.withCString { ptr in
                tandem_cdp_ws_send_text(handle, ptr, text.utf8.count, Int32(max(100, timeoutSec * 1000.0)))
            }
            if rc != 0 {
                closeConnection(conn)
                conn.lock.lock()
                conn.pending.removeValue(forKey: reqId)
                conn.lock.unlock()
                return nil
            }
        } else if let task = conn.task {
            task.send(.string(text)) { [weak self] err in
                if err != nil {
                    self?.closeConnection(conn)
                }
            }
        } else {
            conn.lock.lock()
            conn.pending.removeValue(forKey: reqId)
            conn.lock.unlock()
            return nil
        }

        let waitResult = sem.wait(timeout: .now() + timeoutSec)
        let totalMs = (CFAbsoluteTimeGetCurrent() - tSend) * 1000.0
        poolLock.lock()
        _lastTransportMs = totalMs
        poolLock.unlock()
        conn.lock.lock()
        let entry = conn.pending.removeValue(forKey: reqId)
        conn.lock.unlock()
        if waitResult == .timedOut {
            return nil
        }
        return entry?.response
    }

    private func startCppReceiveLoop(_ conn: Connection) {
        let th = Thread { [weak self] in
            guard let self, let handle = conn.cppHandle else { return }
            while true {
                conn.lock.lock()
                let isClosed = conn.closed
                conn.lock.unlock()
                if isClosed { break }
                var outPtr: UnsafeMutablePointer<CChar>?
                var outLen: Int = 0
                var didClose: Int32 = 0
                let rc = tandem_cdp_ws_recv_text(handle, 500, &outPtr, &outLen, &didClose)
                if rc == 1 {
                    continue
                }
                if rc != 0 || didClose != 0 {
                    if let outPtr { tandem_fast_free(outPtr) }
                    self.closeConnection(conn)
                    self.poolLock.lock()
                    if self.connections[conn.targetId] === conn {
                        self.connections.removeValue(forKey: conn.targetId)
                    }
                    self.poolLock.unlock()
                    break
                }
                if let outPtr {
                    let data = Data(bytes: outPtr, count: outLen)
                    tandem_fast_free(outPtr)
                    self.dispatchIncomingFrame(conn, data: data)
                }
            }
        }
        th.name = "com.8020lab.tandem.cdp-cpp-rx"
        th.start()
    }

    private func dispatchIncomingFrame(_ conn: Connection, data: Data) {
        let p0 = CFAbsoluteTimeGetCurrent()
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let parseMs = (CFAbsoluteTimeGetCurrent() - p0) * 1000.0
        poolLock.lock()
        _lastParseMs = parseMs
        poolLock.unlock()
        if let id = json["id"] as? Int {
            conn.lock.lock()
            if var pending = conn.pending[id] {
                pending.response = json
                conn.pending[id] = pending
                pending.sem.signal()
            }
            conn.lock.unlock()
        } else if let method = json["method"] as? String {
            handleEvent(conn, method: method, params: json["params"] as? [String: Any] ?? [:])
        }
    }

    private func receiveLoop(_ conn: Connection) {
        guard let task = conn.task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.closeConnection(conn)
                self.poolLock.lock()
                if self.connections[conn.targetId] === conn {
                    self.connections.removeValue(forKey: conn.targetId)
                }
                self.poolLock.unlock()
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let s): data = s.data(using: .utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                if let data {
                    self.dispatchIncomingFrame(conn, data: data)
                }
                conn.lock.lock()
                let isClosed = conn.closed
                conn.lock.unlock()
                if !isClosed {
                    self.receiveLoop(conn)
                }
            }
        }
    }

    private static let secretMessageRegexes: [NSRegularExpression] = [
        #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#,
        #"\bsk-[A-Za-z0-9_-]{8,}"#,
        #"\bgh[pousr]_[A-Za-z0-9]{12,}"#,
        #"\bxox[a-z]-[A-Za-z0-9-]{8,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"#,
        #"(?i)(authorization|api[_-]?key|access[_-]?token|token|secret|password)\s*[:=]\s*\S+"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    public static func redactMessage(_ raw: String) -> String {
        var out = raw
        for rx in secretMessageRegexes {
            let range = NSRange(out.startIndex..., in: out)
            out = rx.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "<REDACTED>")
        }
        return out
    }

    public static func sanitizeNetworkURL(_ raw: String) -> String {
        if var comps = URLComponents(string: raw) {
            comps.user = nil
            comps.password = nil
            comps.query = nil
            comps.fragment = nil
            if let s = comps.string {
                return s
            }
        }
        var cleaned = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        cleaned = cleaned.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? cleaned
        if let rx = try? NSRegularExpression(pattern: #"://[^/@]+@"#) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = rx.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "://")
        }
        return cleaned
    }

    private func handleEvent(_ conn: Connection, method: String, params: [String: Any]) {
        switch method {
        case "Runtime.consoleAPICalled":
            let level = (params["type"] as? String ?? "").lowercased()
            guard level == "error" || level == "warning" || level == "assert" else { return }
            let args = params["args"] as? [[String: Any]] ?? []
            let msg = args.compactMap { item -> String? in
                if let v = item["value"] as? String { return v }
                if let d = item["description"] as? String { return d }
                return nil
            }.joined(separator: " ")
            conn.consoleErrors.append([
                "kind": "console",
                "level": level,
                "message": Self.redactMessage(msg),
                "ts": params["timestamp"] as? Double ?? 0
            ])
        case "Runtime.exceptionThrown":
            let details = params["exceptionDetails"] as? [String: Any] ?? [:]
            let desc = (details["exception"] as? [String: Any])?["description"] as? String
            let text = details["text"] as? String ?? "exception"
            conn.consoleErrors.append([
                "kind": "exception",
                "level": "error",
                "message": Self.redactMessage(desc ?? text),
                "line": details["lineNumber"] as? Int ?? 0,
                "col": details["columnNumber"] as? Int ?? 0
            ])
        case "Network.requestWillBeSent":
            if let reqId = params["requestId"] as? String {
                conn.networkTracker.onRequestStarted(requestId: reqId)
                let snap = currentActionSnapshot()
                let method = (params["request"] as? [String: Any])?["method"] as? String ?? "GET"
                conn.lock.lock()
                if conn.requestActionMeta[reqId] == nil {
                    conn.requestActionMeta[reqId] = (seq: snap.seq, action: snap.action, method: method)
                    conn.requestActionOrder.append(reqId)
                    while conn.requestActionOrder.count > 256 {
                        let evicted = conn.requestActionOrder.removeFirst()
                        conn.requestActionMeta.removeValue(forKey: evicted)
                    }
                }
                conn.lock.unlock()
            }
        case "Network.loadingFinished":
            if let reqId = params["requestId"] as? String {
                conn.networkTracker.onRequestEnded(requestId: reqId)
                conn.lock.lock()
                conn.requestActionMeta.removeValue(forKey: reqId)
                conn.requestActionOrder.removeAll { $0 == reqId }
                conn.lock.unlock()
            }
        case "Network.responseReceived":
            let resp = params["response"] as? [String: Any] ?? [:]
            let status = resp["status"] as? Int ?? 0
            let rawURL = resp["url"] as? String ?? ""
            let reqId = params["requestId"] as? String ?? ""
            let mime = resp["mimeType"] as? String ?? ""
            let meta: (seq: Int, action: String, method: String)? = conn.lock.withLock {
                conn.requestActionMeta[reqId]
            }
            if !reqId.isEmpty && status >= 200 && status < 400 {
                let lowerMime = mime.lowercased()
                if lowerMime.contains("json") || lowerMime.contains("html") || lowerMime.contains("text") {
                    var rec: [String: Any] = [
                        "request_id": reqId,
                        "status": status,
                        "mime_type": mime,
                        "url": Self.sanitizeNetworkURL(rawURL)
                    ]
                    if let meta {
                        rec["action_seq"] = meta.seq
                        if !meta.action.isEmpty { rec["action"] = meta.action }
                        rec["method"] = meta.method
                    }
                    conn.networkResponses.append(rec)
                }
            }
            guard status >= 400 else { return }
            conn.networkErrors.append([
                "kind": "http",
                "status": status,
                "url": Self.sanitizeNetworkURL(rawURL),
                "status_text": resp["statusText"] as? String ?? ""
            ])
        case "Network.loadingFailed":
            if let reqId = params["requestId"] as? String {
                conn.networkTracker.onRequestEnded(requestId: reqId)
                conn.lock.lock()
                conn.requestActionMeta.removeValue(forKey: reqId)
                conn.requestActionOrder.removeAll { $0 == reqId }
                conn.lock.unlock()
            }
            conn.networkErrors.append([
                "kind": "load_failed",
                "error_text": params["errorText"] as? String ?? "unknown",
                "canceled": params["canceled"] as? Bool ?? false,
                "type": params["type"] as? String ?? ""
            ])
        case "Browser.downloadWillBegin", "Page.downloadWillBegin":
            let guid = (params["guid"] as? String) ?? ""
            guard !guid.isEmpty else { return }
            let snap = currentActionSnapshot()
            let rec: [String: Any] = [
                "guid": guid,
                "url": Self.sanitizeNetworkURL((params["url"] as? String) ?? ""),
                "suggested_filename": (params["suggestedFilename"] as? String) ?? "",
                "state": "inProgress",
                "action_seq": snap.seq,
                "action": snap.action
            ]
            conn.lock.lock()
            conn.downloadByGuid[guid] = rec
            conn.downloadOrder.removeAll { $0 == guid }
            conn.downloadOrder.append(guid)
            while conn.downloadOrder.count > 32 {
                let evicted = conn.downloadOrder.removeFirst()
                conn.downloadByGuid.removeValue(forKey: evicted)
            }
            conn.lock.unlock()
        case "Browser.downloadProgress", "Page.downloadProgress":
            let guid = (params["guid"] as? String) ?? ""
            guard !guid.isEmpty else { return }
            conn.lock.lock()
            if var rec = conn.downloadByGuid[guid] {
                if let state = params["state"] as? String { rec["state"] = state }
                if let received = params["receivedBytes"] as? NSNumber { rec["received_bytes"] = received.intValue }
                if let total = params["totalBytes"] as? NSNumber { rec["total_bytes"] = total.intValue }
                if let fp = params["filePath"] as? String, !fp.isEmpty { rec["file_path"] = fp }
                conn.downloadByGuid[guid] = rec
            }
            conn.lock.unlock()
        default:
            break
        }
    }

    private func closeConnection(_ conn: Connection) {
        conn.lock.lock()
        if conn.closed {
            conn.lock.unlock()
            return
        }
        conn.closed = true
        let pending = Array(conn.pending.values)
        conn.pending.removeAll()
        conn.lock.unlock()
        for p in pending {
            p.sem.signal()
        }
        if let task = conn.task {
            task.cancel(with: .normalClosure, reason: nil)
        }
        if let handle = conn.cppHandle {
            tandem_cdp_ws_close(handle)
        }
    }
}

/// Manages an isolated zero-focus `--headless=new` Chrome worker process on a loopback CDP port.
/// Never touches the user's running Google Chrome or macOS WindowServer focus.
public final class ManagedHeadlessChrome: @unchecked Sendable {
    public static let defaultTmpDir = "/private/tmp"

    public struct HeadlessReapReport: Equatable, Sendable {
        public let scannedDirs: Int
        public let liveParentSkipped: Int
        public let orphansFound: Int
        public let processesKilled: Int
        public let dirsRemoved: Int

        public init(
            scannedDirs: Int,
            liveParentSkipped: Int,
            orphansFound: Int,
            processesKilled: Int,
            dirsRemoved: Int
        ) {
            self.scannedDirs = scannedDirs
            self.liveParentSkipped = liveParentSkipped
            self.orphansFound = orphansFound
            self.processesKilled = processesKilled
            self.dirsRemoved = dirsRemoved
        }
    }

    public let port: Int
    public let profileDir: String
    private var process: Process?
    private let lock = NSLock()

    public init(port: Int = 9223, profileDir: String? = nil) {
        self.port = port
        let instanceId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        self.profileDir = profileDir ?? ("\(Self.defaultTmpDir)/tandem-headless-\(getpid())-\(port)-\(instanceId)")
    }

    deinit {
        stop()
    }

    public static func parseProfileDirName(_ name: String) -> (parentPid: pid_t, port: Int)? {
        let prefix = "tandem-headless-"
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        let parts = rest.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 3 {
            let suffix = parts[2]
            guard suffix.count == 8,
                  suffix.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
                return nil
            }
        }
        let pidPart = parts[0]
        let portPart = parts[1]
        guard !pidPart.isEmpty,
              !portPart.isEmpty,
              pidPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              let parentPid = Int32(pidPart),
              parentPid > 0,
              let port = Int(portPart),
              port >= 1 && port <= 65535 else {
            return nil
        }
        return (parentPid, port)
    }

    public static func parseSingletonLockTarget(_ target: String) -> pid_t? {
        guard let dashIdx = target.lastIndex(of: "-") else { return nil }
        let suffix = target[target.index(after: dashIdx)...]
        guard !suffix.isEmpty,
              suffix.allSatisfy({ $0.isASCII && $0.isNumber }),
              let pid = Int32(suffix),
              pid > 1 else {
            return nil
        }
        return pid
    }

    public static func isHeadlessChromeArgs(_ args: [String]) -> Bool {
        for arg in args {
            let lower = arg.lowercased()
            if lower == "--headless"
                || lower.hasPrefix("--headless=")
                || lower.hasPrefix("--user-data-dir=/private/tmp/tandem-headless-")
                || lower.hasPrefix("--user-data-dir=/tmp/tandem-headless-") {
                return true
            }
        }
        return false
    }

    private static func canonicalizeTempPath(_ path: String) -> String {
        var norm = (path as NSString).standardizingPath
        while norm.count > 1 && norm.hasSuffix("/") {
            norm.removeLast()
        }
        if norm == "/private/tmp" {
            return "/tmp"
        }
        if norm.hasPrefix("/private/tmp/") {
            return "/tmp/" + norm.dropFirst("/private/tmp/".count)
        }
        if norm == "/private/var" {
            return "/var"
        }
        if norm.hasPrefix("/private/var/") {
            return "/var/" + norm.dropFirst("/private/var/".count)
        }
        return norm
    }

    public static func matchesHeadlessProfileArgs(_ args: [String], profileDir: String) -> Bool {
        let hasHeadlessFlag = args.contains { arg in
            let lower = arg.lowercased()
            return lower == "--headless" || lower.hasPrefix("--headless=")
        }
        guard hasHeadlessFlag else { return false }

        let target = canonicalizeTempPath(profileDir)
        return args.contains { arg in
            guard arg.hasPrefix("--user-data-dir=") else { return false }
            let val = String(arg.dropFirst("--user-data-dir=".count))
            return canonicalizeTempPath(val) == target
        }
    }

    public static func terminateProcessSafely(_ pid: pid_t, waitSec: Double = 1.5) -> Bool {
        guard pid > 1 else { return false }
        _ = Darwin.kill(pid, SIGTERM)
        let deadline = CFAbsoluteTimeGetCurrent() + waitSec
        while CFAbsoluteTimeGetCurrent() < deadline {
            if !SessionJournal.isProcessAlive(pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        _ = Darwin.kill(pid, SIGKILL)
        let killDeadline = CFAbsoluteTimeGetCurrent() + 0.3
        while CFAbsoluteTimeGetCurrent() < killDeadline {
            if !SessionJournal.isProcessAlive(pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return !SessionJournal.isProcessAlive(pid)
    }

    public static func reapOrphans(
        tmpDir: String = defaultTmpDir,
        currentPid: pid_t = getpid(),
        dryRun: Bool = false,
        isProcessAlive: ((pid_t) -> Bool)? = nil,
        processArgs: ((pid_t) -> [String]?)? = nil,
        terminateProcess: ((pid_t) -> Bool)? = nil
    ) -> HeadlessReapReport {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: tmpDir) else {
            return HeadlessReapReport(
                scannedDirs: 0,
                liveParentSkipped: 0,
                orphansFound: 0,
                processesKilled: 0,
                dirsRemoved: 0
            )
        }
        let aliveFn = isProcessAlive ?? SessionJournal.isProcessAlive
        let argsFn = processArgs ?? { ProcessAttribution.processArguments(of: $0) }
        let terminateFn = terminateProcess ?? { Self.terminateProcessSafely($0) }
        let myUID = Darwin.getuid()

        var scannedDirs = 0
        var liveParentSkipped = 0
        var orphansFound = 0
        var processesKilled = 0
        var dirsRemoved = 0

        for name in entries {
            guard let parsed = parseProfileDirName(name) else { continue }
            scannedDirs += 1
            if parsed.parentPid == currentPid {
                liveParentSkipped += 1
                continue
            }
            let fullPath = (tmpDir as NSString).appendingPathComponent(name)
            var st = stat()
            guard Darwin.lstat(fullPath, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == myUID else {
                continue
            }
            if aliveFn(parsed.parentPid) {
                liveParentSkipped += 1
                continue
            }

            orphansFound += 1
            var stillRunning = false
            let lockPath = (fullPath as NSString).appendingPathComponent("SingletonLock")
            if let dest = try? fm.destinationOfSymbolicLink(atPath: lockPath),
               let chromePid = parseSingletonLockTarget(dest),
               aliveFn(chromePid) {
                if let args = argsFn(chromePid) {
                    if matchesHeadlessProfileArgs(args, profileDir: fullPath) {
                        if !dryRun {
                            if terminateFn(chromePid) {
                                processesKilled += 1
                            } else {
                                stillRunning = true
                            }
                        }
                    }
                } else {
                    // Fail safe: live PID with unreadable argv may still own this profileDir.
                    stillRunning = true
                }
            }

            if !dryRun && !stillRunning {
                do {
                    try fm.removeItem(atPath: fullPath)
                    dirsRemoved += 1
                } catch {}
            }
        }

        return HeadlessReapReport(
            scannedDirs: scannedDirs,
            liveParentSkipped: liveParentSkipped,
            orphansFound: orphansFound,
            processesKilled: processesKilled,
            dirsRemoved: dirsRemoved
        )
    }

    public func start(timeoutSec: Double = 8.0) -> Bool {
        lock.lock()
        if let p = process, p.isRunning {
            lock.unlock()
            return true
        }
        lock.unlock()

        let chromeBin = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        guard FileManager.default.isExecutableFile(atPath: chromeBin) else { return false }
        try? FileManager.default.createDirectory(
            atPath: profileDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: chromeBin)
        proc.arguments = [
            "--headless=new",
            "--remote-debugging-port=\(port)",
            "--user-data-dir=\(profileDir)",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-sync",
            "--disable-extensions",
            "--window-size=1440,900",
            "about:blank"
        ]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return false
        }
        lock.lock()
        process = proc
        lock.unlock()

        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSec
        let probe = ChromeCDPClient()
        while CFAbsoluteTimeGetCurrent() < deadline {
            if !proc.isRunning { return false }
            if probe.listTargets(port: port, timeoutSec: 0.4) != nil {
                return true
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        stop()
        return false
    }

    public func stop() {
        lock.lock()
        let proc = process
        process = nil
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
            let end = CFAbsoluteTimeGetCurrent() + 2.0
            while proc.isRunning && CFAbsoluteTimeGetCurrent() < end {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(atPath: profileDir)
    }
}

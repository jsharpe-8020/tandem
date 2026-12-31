import AppKit
import ApplicationServices
import CryptoKit
import CTandemFast
import Darwin
import Foundation
import JavaScriptCore

/// Safe bridge to Google Chrome tabs, navigation, redacted DOM snapshots, and constrained JS evaluation
/// via Apple Events (`osascript`) with CDP (`http://127.0.0.1:9222/json/list`) fallback for tab discovery.
public final class ChromeBridge {
    private static let blockedURLSchemes = [
        "chrome://",
        "chrome-extension://",
        "chrome-untrusted://",
        "chrome-search://",
        "devtools://",
        "view-source:",
        "edge://",
        "brave://",
        "about:",
        "file://",
        "javascript:",
        "data:",
        "blob:",
        "filesystem:"
    ]

    private static let forbiddenJSTokens = [
        "document.cookie",
        "localstorage",
        "sessionstorage",
        "indexeddb",
        "navigator.credentials",
        "chrome.runtime",
        "chrome.storage",
        "type=password",
        "type=\"password\"",
        "type='password'",
        "fetch(",
        "xmlhttprequest",
        "sendbeacon",
        "new image",
        "websocket",
        "eventsource",
        "eval(",
        "function(",
        "import(",
        "atob(",
        "fromcharcode",
        "reflect.",
        "globalthis[",
        "window[",
        "document[",
        "__agydomrefs",
        "navigator.modelcontext.calltool",
        "top[",
        "self[",
        "parent[",
        "frames[",
        "this[",
        "constructor",
        "prototype",
        "getownpropertydescriptor",
        "createelement('script')",
        "createelement(\"script\")",
        "createelement('img')",
        "createelement(\"img\")",
        "{cookie",
        "cookie}"
    ]

    public let osaCache: OSAScriptCache
    public let osaWorker: PersistentOSAWorker
    public let cdpClient: ChromeCDPClient
    private let domSnapshotLock = NSLock()
    private let backendLock = NSLock()
    private let headlessLock = NSLock()
    private var headlessChrome: ManagedHeadlessChrome?
    private var headlessInFlight: Int = 0
    private var extraHeadlessWorkers: [ObjectIdentifier: ManagedHeadlessChrome] = [:]
    private var _lastAppleScriptBackend: String = "osa_worker"
    private var _osaExecAccumMs: Double = 0
    private var tabWindowCache: [Int: Int] = [:]
    private var cachedChromePid: (pid: pid_t, at: CFAbsoluteTime)?
    private var previousDOMFingerprints: [String: (url: String, domHash: String, counts: [String: Int])] = [:]

    public static func isHeadlessChromeProcess(pid: pid_t) -> Bool {
        guard pid > 0, let args = ProcessAttribution.processArguments(of: pid) else { return false }
        return ManagedHeadlessChrome.isHeadlessChromeArgs(args)
    }

    public static func runningGUIChromeApps() -> [NSRunningApplication] {
        let filtered = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").filter {
            !$0.isTerminated && !isHeadlessChromeProcess(pid: $0.processIdentifier)
        }
        let regular = filtered.filter { $0.activationPolicy == .regular }
        let other = filtered.filter { $0.activationPolicy != .regular }
        return regular + other
    }

    public var hasActiveHeadlessChrome: Bool {
        headlessLock.withLock { headlessInFlight > 0 || !extraHeadlessWorkers.isEmpty }
    }

    public func reapOrphanHeadlessChromeIfMultipleRunning() {
        let count = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
            .filter { !$0.isTerminated }.count
        guard count > 1 else { return }
        if !hasActiveHeadlessChrome {
            stopHeadlessChrome()
        }
        _ = ManagedHeadlessChrome.reapOrphans()
        backendLock.lock()
        cachedChromePid = nil
        backendLock.unlock()
    }

    public func attachHeadlessChromeForTesting(_ worker: ManagedHeadlessChrome) {
        headlessLock.lock()
        let old = headlessChrome
        headlessChrome = worker
        headlessInFlight = 0
        headlessLock.unlock()
        old?.stop()
    }

    public func ensureHeadlessChrome(port: Int = 9223) -> Int? {
        guard port > 0 && port <= 65535 else { return nil }
        _ = ManagedHeadlessChrome.reapOrphans()
        var staleToStop: ManagedHeadlessChrome?
        headlessLock.lock()
        if let existing = headlessChrome {
            if existing.port == port {
                headlessLock.unlock()
                if cdpClient.isEndpointReachable(port: port) {
                    return port
                }
                headlessLock.lock()
                if headlessChrome === existing && headlessInFlight == 0 {
                    headlessChrome = nil
                    staleToStop = existing
                } else if headlessInFlight > 0 {
                    headlessLock.unlock()
                    return nil
                }
            } else if headlessInFlight > 0 {
                headlessLock.unlock()
                return nil
            } else {
                headlessChrome = nil
                staleToStop = existing
            }
        }
        headlessLock.unlock()
        staleToStop?.stop()

        let worker = ManagedHeadlessChrome(port: port)
        guard worker.start(timeoutSec: 8.0) else {
            worker.stop()
            return nil
        }
        var superseded: ManagedHeadlessChrome?
        headlessLock.lock()
        if headlessInFlight == 0 {
            superseded = headlessChrome
            headlessChrome = worker
        } else if let existing = headlessChrome, existing.port == port {
            headlessLock.unlock()
            worker.stop()
            return port
        } else {
            headlessLock.unlock()
            worker.stop()
            return nil
        }
        headlessLock.unlock()
        superseded?.stop()
        return port
    }

    private func acquireHeadlessScrapeWorker(port: Int = 9223) -> (port: Int, worker: ManagedHeadlessChrome, isExtra: Bool)? {
        guard port > 0 && port <= 65535 else { return nil }
        _ = ManagedHeadlessChrome.reapOrphans()
        var staleToStop: ManagedHeadlessChrome?
        var spawnAsExtra = false

        headlessLock.lock()
        if let existing = headlessChrome {
            if existing.port == port {
                headlessInFlight += 1
                headlessLock.unlock()
                if cdpClient.isEndpointReachable(port: port) {
                    return (port, existing, false)
                }
                headlessLock.lock()
                headlessInFlight = max(0, headlessInFlight - 1)
                if headlessChrome === existing && headlessInFlight == 0 {
                    headlessChrome = nil
                    staleToStop = existing
                }
            } else if headlessInFlight > 0 {
                spawnAsExtra = true
            } else {
                headlessChrome = nil
                staleToStop = existing
            }
        }
        headlessLock.unlock()
        staleToStop?.stop()

        let worker = ManagedHeadlessChrome(port: port)
        guard worker.start(timeoutSec: 8.0) else {
            worker.stop()
            return nil
        }

        if spawnAsExtra {
            headlessLock.lock()
            extraHeadlessWorkers[ObjectIdentifier(worker)] = worker
            headlessLock.unlock()
            return (port, worker, true)
        }

        var installedAsExtra = false
        var idleReplaced: ManagedHeadlessChrome?
        headlessLock.lock()
        if headlessChrome == nil {
            headlessChrome = worker
            headlessInFlight += 1
        } else if let existing = headlessChrome, existing.port == port {
            extraHeadlessWorkers[ObjectIdentifier(worker)] = worker
            installedAsExtra = true
        } else if headlessInFlight > 0 {
            extraHeadlessWorkers[ObjectIdentifier(worker)] = worker
            installedAsExtra = true
        } else {
            idleReplaced = headlessChrome
            headlessChrome = worker
            headlessInFlight += 1
        }
        headlessLock.unlock()
        idleReplaced?.stop()
        return (port, worker, installedAsExtra)
    }

    private func releaseHeadlessScrapeWorker(_ worker: ManagedHeadlessChrome, isExtra: Bool) {
        var toStop: ManagedHeadlessChrome?
        headlessLock.lock()
        if isExtra {
            extraHeadlessWorkers.removeValue(forKey: ObjectIdentifier(worker))
            toStop = worker
        } else {
            headlessInFlight = max(0, headlessInFlight - 1)
            if headlessInFlight == 0 && headlessChrome === worker {
                headlessChrome = nil
                toStop = worker
            }
        }
        headlessLock.unlock()
        toStop?.stop()
    }

    public func stopHeadlessChrome() {
        headlessLock.lock()
        let primary = headlessChrome
        headlessChrome = nil
        headlessInFlight = 0
        let extras = Array(extraHeadlessWorkers.values)
        extraHeadlessWorkers.removeAll()
        headlessLock.unlock()
        primary?.stop()
        for w in extras {
            w.stop()
        }
    }

    public static var isDirectAEEnabled: Bool {
        ProcessInfo.processInfo.environment["TANDEM_DIRECT_AE"] != "0"
    }

    private func resolveDirectChromePid() -> pid_t? {
        guard Self.isDirectAEEnabled else { return nil }
        let now = CFAbsoluteTimeGetCurrent()
        backendLock.lock()
        if let c = cachedChromePid, (now - c.at) < 5.0, kill(c.pid, 0) == 0, !Self.isHeadlessChromeProcess(pid: c.pid) {
            backendLock.unlock()
            return c.pid
        }
        backendLock.unlock()
        guard let pid = Self.runningGUIChromeApps().first?.processIdentifier,
              pid > 0 else { return nil }
        backendLock.lock()
        cachedChromePid = (pid, now)
        backendLock.unlock()
        return pid
    }

    public func cacheTabWindow(tabId: Int, chromeWindowId: Int) {
        guard tabId > 0, chromeWindowId > 0 else { return }
        backendLock.lock()
        tabWindowCache[tabId] = chromeWindowId
        backendLock.unlock()
    }

    private func cachedWindowId(forTabId tabId: Int) -> Int? {
        backendLock.lock()
        defer { backendLock.unlock() }
        return tabWindowCache[tabId]
    }

    private func invalidateTabWindow(tabId: Int) {
        backendLock.lock()
        tabWindowCache.removeValue(forKey: tabId)
        backendLock.unlock()
    }

    private static func isBlockedDirectAEURL(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("about:") { return true }
        return blockedURLSchemes.contains { lower.hasPrefix($0) }
    }

    /// Thread-safe backend used by the most recent AppleScript execution (`"osa_worker"` or `"osascript"`).
    public var lastAppleScriptBackend: String {
        backendLock.lock()
        defer { backendLock.unlock() }
        return _lastAppleScriptBackend
    }

    private func setLastAppleScriptBackend(_ backend: String) {
        backendLock.lock()
        _lastAppleScriptBackend = backend
        backendLock.unlock()
    }

    public func resetOsaExecMs() {
        backendLock.lock()
        _osaExecAccumMs = 0
        backendLock.unlock()
    }

    public func consumeOsaExecMs() -> Double {
        backendLock.lock()
        defer { backendLock.unlock() }
        let ms = _osaExecAccumMs
        _osaExecAccumMs = 0
        return ms
    }

    private func addOsaExecMs(_ ms: Double) {
        guard ms.isFinite, ms > 0 else { return }
        backendLock.lock()
        _osaExecAccumMs += ms
        backendLock.unlock()
    }

    public init(
        osaCache: OSAScriptCache = OSAScriptCache(),
        osaWorker: PersistentOSAWorker = PersistentOSAWorker(),
        cdpClient: ChromeCDPClient = ChromeCDPClient()
    ) {
        self.osaCache = osaCache
        self.osaWorker = osaWorker
        self.cdpClient = cdpClient
    }

    public static func formatCompactDOMLine(_ el: [String: Any]) -> String {
        let idx = (el["index"] as? NSNumber)?.intValue ?? -1
        let tag = (el["tag"] as? String) ?? "el"
        let role = (el["role"] as? String) ?? ""
        let kind = role.isEmpty ? tag : role
        let label = ((el["label"] as? String) ?? "").replacingOccurrences(of: "\"", with: "\\\"")
        var parts = ["[\(idx)] \(kind)"]
        if !label.isEmpty {
            parts.append("\"\(label)\"")
        }
        if let val = el["value"] as? String, !val.isEmpty {
            let clean = val.replacingOccurrences(of: "\"", with: "\\\"")
            parts.append("val=\"\(clean)\"")
        }
        if (el["redacted"] as? Bool) == true {
            parts.append("[redacted]")
        }
        if (el["disabled"] as? Bool) == true {
            parts.append("[disabled]")
        }
        if (el["is_new"] as? Bool) == true {
            parts.append("[new]")
        }
        return parts.joined(separator: " ")
    }

    /// Annotate newly surfaced interactive DOM elements with `is_new: true` compared
    /// to the previous snapshot of the same tab + URL using length-prefixed multiset counts.
    public func annotateNewElements(
        tabKey: String,
        url: String,
        elements: [[String: Any]]
    ) -> (elements: [[String: Any]], newCount: Int) {
        let res = annotateNewElementsWithDelta(tabKey: tabKey, url: url, domHash: "", elements: elements)
        return (res.elements, res.newCount)
    }

    public func annotateNewElementsWithDelta(
        tabKey: String,
        url: String,
        domHash: String,
        elements: [[String: Any]]
    ) -> (elements: [[String: Any]], newCount: Int, removedCount: Int, unchanged: Bool) {
        func fingerprint(_ el: [String: Any]) -> String {
            let tag = el["tag"] as? String ?? ""
            let role = el["role"] as? String ?? ""
            let label = el["label"] as? String ?? ""
            let href = el["href"] as? String ?? ""
            return "\(tag.utf8.count):\(tag);\(role.utf8.count):\(role);\(label.utf8.count):\(label);\(href.utf8.count):\(href)"
        }
        let fps = elements.map(fingerprint)
        var currentCounts: [String: Int] = [:]
        currentCounts.reserveCapacity(fps.count)
        for fp in fps {
            currentCounts[fp, default: 0] += 1
        }
        domSnapshotLock.lock()
        let prev = previousDOMFingerprints[tabKey]
        if previousDOMFingerprints.count >= 32 {
            previousDOMFingerprints.removeAll()
        }
        previousDOMFingerprints[tabKey] = (url: url, domHash: domHash, counts: currentCounts)
        domSnapshotLock.unlock()

        guard let prev, prev.url == url else {
            return (elements, 0, 0, false)
        }
        if !domHash.isEmpty && !prev.domHash.isEmpty && prev.domHash == domHash && prev.counts == currentCounts {
            return (elements, 0, 0, true)
        }
        var remaining = prev.counts
        var newCount = 0
        let tagged = zip(elements, fps).map { el, fp -> [String: Any] in
            if let c = remaining[fp], c > 0 {
                remaining[fp] = c - 1
                return el
            }
            var copy = el
            copy["is_new"] = true
            newCount += 1
            return copy
        }
        let removedCount = remaining.values.reduce(0, +)
        return (tagged, newCount, removedCount, false)
    }

    // MARK: - Fail-Closed Security Validators

    /// Strict loopback allowlist for outbound CDP HTTP/WebSocket connections.
    /// Accepts ONLY `localhost`, numeric IPv4 `127.0.0.0/8`, numeric IPv6 `::1`,
    /// or numeric IPv4-mapped IPv6 `::ffff:127.0.0.0/8`. Rejects `0.0.0.0`, `::`,
    /// and attacker DNS names like `127.evil.com` or `[::ffff:127.evil.com]`.
    public static func isStrictLoopbackConnectHost(_ rawHost: String) -> Bool {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" {
            return true
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return (UInt32(bigEndian: addr4.s_addr) >> 24) == 127
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return withUnsafeBytes(of: addr6.__u6_addr.__u6_addr8) { raw -> Bool in
                guard raw.count == 16 else { return false }
                let first10Zero = raw[0..<10].allSatisfy { $0 == 0 }
                if first10Zero && raw[10] == 0 && raw[11] == 0 && raw[12] == 0 && raw[13] == 0 && raw[14] == 0 && raw[15] == 1 {
                    return true
                }
                if first10Zero && raw[10] == 0xff && raw[11] == 0xff && raw[12] == 127 {
                    return true
                }
                return false
            }
        }
        return false
    }

    /// Strict validator for Chrome DevTools target IDs to prevent path traversal in `/json/close/` and `/json/activate/`.
    public static func isValidCDPTargetId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39) || // 0-9
                (v >= 0x41 && v <= 0x5A) ||    // A-Z
                (v >= 0x61 && v <= 0x7A) ||    // a-z
                v == 0x2D || v == 0x5F         // - _
        }
    }

    /// Match a CDP target URL against a caller substring without letting query/fragment decoys spoof a host/path match.
    public static func cdpURLMatchesNeedle(url: String, needle: String) -> Bool {
        if needle.contains("?") || needle.contains("#") {
            return url.localizedCaseInsensitiveContains(needle)
        }
        let base: String
        if var comps = URLComponents(string: url) {
            comps.query = nil
            comps.fragment = nil
            base = comps.string ?? url
        } else {
            let noFrag = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? url
            base = noFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? noFrag
        }
        return base.localizedCaseInsensitiveContains(needle)
    }

    public static func isCDPLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "0.0.0.0" || host == "::1" || host == "::" {
            return true
        }
        if host.hasPrefix("127.") {
            return true
        }
        if host.hasPrefix("::ffff:") || host.hasPrefix("0:0:0:0:0:ffff:") {
            let suffix = host.components(separatedBy: ":").last ?? ""
            return suffix.hasPrefix("127.") || suffix == "0.0.0.0" || suffix.hasPrefix("7f")
        }
        return false
    }

    private static func unescapeJSSequences(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next == "u", i + 2 < scalars.count {
                    if scalars[i + 2] == "{" {
                        var j = i + 3
                        var hex = ""
                        while j < scalars.count && scalars[j] != "}" && hex.count <= 6 {
                            hex.unicodeScalars.append(scalars[j])
                            j += 1
                        }
                        if j < scalars.count && scalars[j] == "}", let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                            out.unicodeScalars.append(us)
                            i = j + 1
                            continue
                        }
                    } else if i + 5 < scalars.count {
                        let hex = String(String.UnicodeScalarView(scalars[(i + 2)...(i + 5)]))
                        if let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                            out.unicodeScalars.append(us)
                            i += 6
                            continue
                        }
                    }
                } else if next == "x", i + 3 < scalars.count {
                    let hex = String(String.UnicodeScalarView(scalars[(i + 2)...(i + 3)]))
                    if let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                        out.unicodeScalars.append(us)
                        i += 4
                        continue
                    }
                }
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func stripJSComments(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        var quote: Character? = nil
        var escaped = false
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == q {
                    quote = nil
                }
                i += 1
                continue
            }
            if c == "'" || c == "\"" || c == "`" {
                quote = c
                out.append(c)
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count {
                let n = chars[i + 1]
                if n == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                        i += 1
                    }
                    i = min(i + 2, chars.count)
                    continue
                }
                if n == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                        i += 1
                    }
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func foldJSStringConcatenations(_ input: String) -> String {
        var cur = input
        for q in ["\"", "'", "`"] {
            let pattern = "\(q)([^\(q)\\\\]*)\(q)\\s*\\+\\s*\(q)([^\(q)\\\\]*)\(q)"
            while let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(cur.startIndex..<cur.endIndex, in: cur)
                let replaced = regex.stringByReplacingMatches(in: cur, options: [], range: range, withTemplate: "\(q)$1$2\(q)")
                if replaced == cur { break }
                cur = replaced
            }
        }
        return cur
    }

    /// Validate any target or active tab URL before inspecting DOM, executing JS, focusing, or navigating.
    public static func validateTargetURL(_ rawURL: String) -> Result<Void, CUError> {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(CUError(.invalidParams, "Chrome target URL cannot be empty."))
        }
        let lower = trimmed.lowercased()
        for scheme in blockedURLSchemes where lower.hasPrefix(scheme) {
            return .failure(CUError(.deniedApp, "Blocked Chrome internal/restricted URL scheme: \(scheme)"))
        }
        if let parsed = URL(string: trimmed), let host = parsed.host, let port = parsed.port,
           port == 9222 && isCDPLoopbackHost(host) {
            return .failure(CUError(.deniedApp, "Blocked Chrome CDP remote-debugging endpoint URL."))
        }
        if let range = lower.range(of: #"://([^/?#]+):9222(?=[/?#]|$)"#, options: .regularExpression) {
            let authority = String(lower[range].dropFirst(3).dropLast(5))
            let hostPart = authority.components(separatedBy: "@").last ?? authority
            if isCDPLoopbackHost(hostPart) {
                return .failure(CUError(.deniedApp, "Blocked Chrome CDP remote-debugging endpoint URL."))
            }
        }
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: "", url: trimmed) {
            return .failure(CUError(.needsHuman, sensitive))
        }
        return .success(())
    }

    /// Require explicit http:// or https:// scheme for navigation, then enforce target URL rules.
    public static func validateNavigationURL(_ rawURL: String) -> Result<Void, CUError> {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return .failure(CUError(.deniedApp, "Navigation requires an explicit http:// or https:// URL."))
        }
        return validateTargetURL(trimmed)
    }

    /// Validate caller-supplied JS expression syntax (preventing statement breakout), length, and forbidden APIs.
    public static func validateJavaScript(_ js: String) -> Result<Void, CUError> {
        let trimmed = js.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(CUError(.invalidParams, "cu_chrome(action:'eval') requires non-empty js."))
        }
        guard trimmed.utf8.count <= 32_768 else {
            return .failure(CUError(.invalidParams, "JavaScript snippet exceeds 32,768 byte limit."))
        }
        let unescaped = unescapeJSSequences(trimmed)
        let uncommented = stripJSComments(unescaped)
        let folded = foldJSStringConcatenations(uncommented)
        let lower = folded.lowercased()
        // Normalize whitespace and optional chaining (`document ?. cookie`, `window [`) before token matching.
        let compact = lower
            .replacingOccurrences(of: "?.", with: ".")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        let rawCompact = trimmed.lowercased()
            .replacingOccurrences(of: "?.", with: ".")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        for token in forbiddenJSTokens {
            let compactToken = token.replacingOccurrences(of: " ", with: "")
            if lower.contains(token) || compact.contains(compactToken) || rawCompact.contains(compactToken) {
                return .failure(CUError(.deniedApp, "Blocked restricted JavaScript token '\(token)' in cu_chrome eval (security policy forbids cookie/storage/network/prototype access). If '\(token)' is plain text/data, pass it via args:{...} and read args.* in js."))
            }
        }
        if lower.range(of: #"(?:\{|,)\s*cookie\s*(?::|=|\}|,)"#, options: .regularExpression) != nil ||
           lower.range(of: #"["'`]cookie["'`]"#, options: .regularExpression) != nil {
            return .failure(CUError(.deniedApp, "Blocked restricted JavaScript access/destructuring of 'cookie' in cu_chrome eval."))
        }
        if lower.range(of: #"(?:^|[^a-z0-9_$.])(?:fetch|eval)\s*\(|(?:,|\[|\()\s*(?:fetch|eval)\s*(?:\)|\]|,)"#, options: .regularExpression) != nil {
            return .failure(CUError(.deniedApp, "Blocked restricted indirect call to fetch/eval in cu_chrome eval."))
        }

        // Parse as a single strict arrow-expression in JavaScriptCore without executing it,
        // preventing expression-breakout injections like `1)); evil(); ((1`.
        guard let ctx = JSContext() else {
            return .failure(CUError(.actionFailed, "Failed to initialize JS parser."))
        }
        var parseErr: String?
        ctx.exceptionHandler = { _, exc in
            parseErr = exc?.toString() ?? "SyntaxError"
        }
        _ = ctx.evaluateScript("const __agy_check = () => (\n\(trimmed)\n);")
        if let parseErr {
            return .failure(CUError(.invalidParams, "Invalid or multi-statement JS expression: \(parseErr). Wrap multi-statement code in an invoked arrow IIFE: (() => { ... })()."))
        }
        return .success(())
    }

    private static func validatePositiveIndices(windowIndex: Int?, tabIndex: Int?, tabId: Int?) throws {
        if let w = windowIndex, w < 1 {
            throw CUError(.invalidParams, "window_index must be >= 1 (got \(w)).")
        }
        if let t = tabIndex, t < 1 {
            throw CUError(.invalidParams, "tab_index must be >= 1 (got \(t)).")
        }
        if let tid = tabId, tid < 1 {
            throw CUError(.invalidParams, "tab_id must be >= 1 (got \(tid)).")
        }
    }

    /// Parse integer descriptors from AppleScript, including scientific notation (e.g. `5.36870912E+8`) for values >= 2^29.
    public static func parseAppleScriptInt(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed) {
            return direct
        }
        if let dec = Decimal(string: trimmed) {
            let ns = NSDecimalNumber(decimal: dec)
            let d = ns.doubleValue
            // Double(Int.max) rounds up to 2^63 (9223372036854775808.0), so Int(exactly:) prevents trap on 2^63.
            if d.isFinite && d >= -9223372036854775808.0 && d < 9223372036854775808.0 {
                let rounded = d.rounded()
                if abs(d - rounded) < 0.001, let exact = Int(exactly: rounded) {
                    return exact
                }
            }
        }
        return nil
    }

    /// Extract normalized registrable-ish host used for user-navigation detection before closing an owned tab.
    public static func normalizedHost(for rawURL: String) -> String {
        guard let host = URL(string: rawURL)?.host?.lowercased(), !host.isEmpty else {
            return ""
        }
        if host.hasPrefix("www.") && host.count > 4 {
            return String(host.dropFirst(4))
        }
        return host
    }

    private static let knownRedirectShorteners: Set<String> = [
        "lnkd.in", "t.co", "bit.ly", "tinyurl.com", "goo.gl", "youtu.be", "ow.ly", "buff.ly"
    ]

    /// Determine expected host when safely closing an owned tab.
    /// If an un-waited tab is still recorded at a known URL shortener, skip host pinning so redirects can close cleanly.
    public static func expectedHostForClose(initialURL: String, lastAgentURL: String) -> String {
        let initHost = normalizedHost(for: initialURL)
        if lastAgentURL == initialURL && knownRedirectShorteners.contains(initHost) {
            return ""
        }
        return normalizedHost(for: lastAgentURL)
    }

    private static func chromeSensitiveAppleScriptList() -> String {
        // AppleScript `contains` lacks negative-lookahead regex, so keep `.env` word-boundary enforcement in Swift `validateTargetURL`
        // while preserving `.env` in `SecurityPolicy.chromeSensitiveSignals` for full catalog parity.
        let items = SecurityPolicy.chromeSensitiveSignals
            .filter { $0 != ".env" }
            .map { sig in
                let esc = sig.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(esc)\""
            }
        return "{\(items.joined(separator: ", "))}"
    }

    // MARK: - Actions

    public static func tabsScript() -> String {
        // Use ASCII Record Separator (30) and Unit Separator (31) so titles with newlines/tabs never corrupt parsing.
        // Fetch id/URL/title lists in bulk per window (3 Apple Events per window instead of 3 per tab).
        return #"""
        tell application "Google Chrome"
            if (count of windows) = 0 then return ""
            set rs to character id 30
            set us to character id 31
            set outList to ""
            set wCount to count of windows
            repeat with wIdx from 1 to wCount
                set w to window wIdx
                set wId to (id of w) as text
                set activeIdx to active tab index of w
                set bStr to ""
                try
                    set b to bounds of w
                    if (count of b) = 4 then
                        set bStr to ((item 1 of b) as text) & "," & ((item 2 of b) as text) & "," & ((item 3 of b) as text) & "," & ((item 4 of b) as text)
                    end if
                end try
                set tCount to count of tabs of w
                if tCount > 0 then
                    set tIds to id of tabs of w
                    set tUrls to URL of tabs of w
                    set tTitles to title of tabs of w
                    repeat with tIdx from 1 to tCount
                        set tId to (item tIdx of tIds) as text
                        set u to item tIdx of tUrls
                        set ttl to item tIdx of tTitles
                        set isAct to "false"
                        if tIdx = activeIdx then set isAct to "true"
                        set rec to (wIdx as text) & us & (tIdx as text) & us & isAct & us & wId & us & tId & us & bStr & us & u & us & ttl
                        if outList is "" then
                            set outList to rec
                        else
                            set outList to outList & rs & rec
                        end if
                    end repeat
                end if
            end repeat
            return outList
        end tell
        """#
    }

    private static func parseWindowBounds(_ raw: String) -> GlobalRect? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nums = trimmed.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 4 else { return nil }
        let width = max(0, nums[2] - nums[0])
        let height = max(0, nums[3] - nums[1])
        guard width > 0, height > 0 else { return nil }
        return GlobalRect(x: nums[0], y: nums[1], width: width, height: height)
    }

    /// Match Chrome AppleScript window IDs to macOS CGWindowIDs by bounds (with 1-to-1 fallback).
    public static func matchChromeWindowsToCGWindows(
        chromeWindows: [(chromeWindowId: Int, bounds: GlobalRect?)],
        cgWindows: [(windowId: CGWindowID, frame: GlobalRect)],
        tolerance: Double = 6.0
    ) -> [Int: CGWindowID] {
        var result: [Int: CGWindowID] = [:]
        var usedChromeIds: Set<Int> = []
        var usedCGIds: Set<CGWindowID> = []

        var candidates: [(chromeId: Int, cgId: CGWindowID, delta: Double)] = []
        for cw in chromeWindows {
            guard let b = cw.bounds else { continue }
            for cg in cgWindows {
                let dx = abs(b.x - cg.frame.x)
                let dy = abs(b.y - cg.frame.y)
                let dw = abs(b.width - cg.frame.width)
                let dh = abs(b.height - cg.frame.height)
                if dx <= tolerance && dy <= tolerance && dw <= tolerance && dh <= tolerance {
                    candidates.append((cw.chromeWindowId, cg.windowId, dx + dy + dw + dh))
                }
            }
        }
        candidates.sort {
            if $0.delta != $1.delta { return $0.delta < $1.delta }
            if $0.chromeId != $1.chromeId { return $0.chromeId < $1.chromeId }
            return $0.cgId < $1.cgId
        }
        for c in candidates {
            if !usedChromeIds.contains(c.chromeId) && !usedCGIds.contains(c.cgId) {
                result[c.chromeId] = c.cgId
                usedChromeIds.insert(c.chromeId)
                usedCGIds.insert(c.cgId)
            }
        }

        let remainingChrome = chromeWindows.filter { !usedChromeIds.contains($0.chromeWindowId) }
        let remainingCG = cgWindows.filter { !usedCGIds.contains($0.windowId) }
        if remainingChrome.count == 1 && remainingCG.count == 1 {
            result[remainingChrome[0].chromeWindowId] = remainingCG[0].windowId
        }
        return result
    }

    public func tabs() throws -> [String: Any] {
        var directRaw: String?
        if let pid = resolveDirectChromePid() {
            let t0 = CFAbsoluteTimeGetCurrent()
            var outPtr: UnsafeMutablePointer<CChar>?
            var status: Int32 = 0
            let rc = tandem_ae_chrome_list_tabs(pid, 4000, &outPtr, &status)
            addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            if rc == 0, let outPtr {
                directRaw = String(cString: outPtr)
                tandem_fast_free(outPtr)
                setLastAppleScriptBackend("direct_ae")
            } else if let outPtr {
                tandem_fast_free(outPtr)
            }
        }

        let parseAndBuild: (String, String) -> [String: Any] = { rawInput, backendLabel in
            var tabItems: [[String: Any]] = []
            var windowOrder: [Int] = []
            var windowMeta: [Int: (windowIndex: Int, tabCount: Int, activeTabId: Int?, activeTabRestricted: Bool, bounds: GlobalRect?)] = [:]
            let raw = rawInput.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            if !raw.isEmpty {
                let records = raw.split(separator: Character(UnicodeScalar(30)), omittingEmptySubsequences: true)
                for rec in records {
                    let parts = rec.split(separator: Character(UnicodeScalar(31)), maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
                    guard parts.count >= 8,
                          let wIdx = ChromeBridge.parseAppleScriptInt(parts[0]),
                          let tIdx = ChromeBridge.parseAppleScriptInt(parts[1]),
                          let wId = ChromeBridge.parseAppleScriptInt(parts[3]),
                          let tId = ChromeBridge.parseAppleScriptInt(parts[4]) else { continue }
                    self.cacheTabWindow(tabId: tId, chromeWindowId: wId)
                    let bounds = ChromeBridge.parseWindowBounds(parts[5])
                    let url = parts[6]
                    let cleanTitle = parts[7].replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                    let isActive = parts[2] == "true"
                    let isRestricted = ChromeBridge.isRestrictedOrSensitiveTab(title: cleanTitle, url: url)
                    tabItems.append([
                        "window_index": wIdx,
                        "tab_index": tIdx,
                        "chrome_window_id": wId,
                        "tab_id": tId,
                        "active": isActive,
                        "url": isRestricted ? "<RESTRICTED>" : url,
                        "title": isRestricted ? "<REDACTED>" : cleanTitle,
                        "restricted": isRestricted
                    ])
                    if var existing = windowMeta[wId] {
                        existing.tabCount += 1
                        if isActive {
                            existing.activeTabId = tId
                            existing.activeTabRestricted = isRestricted
                        }
                        if existing.bounds == nil { existing.bounds = bounds }
                        windowMeta[wId] = existing
                    } else {
                        windowOrder.append(wId)
                        windowMeta[wId] = (
                            windowIndex: wIdx,
                            tabCount: 1,
                            activeTabId: isActive ? tId : nil,
                            activeTabRestricted: isActive ? isRestricted : false,
                            bounds: bounds
                        )
                    }
                }
            }
            let windowItems: [[String: Any]] = windowOrder.compactMap { wId in
                guard let meta = windowMeta[wId] else { return nil }
                var entry: [String: Any] = [
                    "window_index": meta.windowIndex,
                    "chrome_window_id": wId,
                    "tab_count": meta.tabCount,
                    "active_tab_restricted": meta.activeTabRestricted
                ]
                if let activeId = meta.activeTabId {
                    entry["active_tab_id"] = activeId
                }
                if let b = meta.bounds {
                    entry["bounds"] = b.toArray()
                }
                return entry
            }
            return [
                "ok": true,
                "action": "tabs",
                "backend": backendLabel,
                "count": tabItems.count,
                "tabs": tabItems,
                "windows": windowItems
            ]
        }

        if let directRaw {
            return parseAndBuild(directRaw, "direct_ae")
        }

        let script = ChromeBridge.tabsScript()

        var appleScriptErrStderr: String?
        do {
            let res = try runAppleScript(script, timeoutSec: 5.0)
            if res.exitCode == 0 {
                return parseAndBuild(res.stdout, "apple_events")
            }
            appleScriptErrStderr = res.stderr
        } catch {
            appleScriptErrStderr = error.localizedDescription
        }

        if let cdpTabs = fetchCDPTabs() {
            return [
                "ok": true,
                "action": "tabs",
                "backend": "cdp",
                "count": cdpTabs.count,
                "tabs": cdpTabs
            ]
        }

        if let errText = appleScriptErrStderr {
            let mapped = mapAppleScriptError(errText)
            if mapped.code == .needsPermission {
                throw mapped
            }
        }

        throw CUError(
            .actionFailed,
            "Failed to list Google Chrome tabs via Apple Events or local CDP (127.0.0.1:9222). Ensure Google Chrome is open and Automation permissions are allowed."
        )
    }

    public static func focusTabScript(background: Bool) -> String {
        let badList = chromeSensitiveAppleScriptList()
        if background {
            return """
            on run argv
                set wIdx to (item 1 of argv) as integer
                set tIdx to (item 2 of argv) as integer
                set tIdStr to item 3 of argv
                set us to character id 31
                tell application "Google Chrome"
                    if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                    set targetWin to missing value
                    set targetTabIdx to 0
                    if tIdStr is not "" and tIdStr is not "0" then
                        repeat with w in windows
                            repeat with k from 1 to (count of tabs of w)
                                if ((id of tab k of w) as text) = tIdStr then
                                    set targetWin to w
                                    set targetTabIdx to k
                                    exit repeat
                                end if
                            end repeat
                            if targetWin is not missing value then exit repeat
                        end repeat
                        if targetWin is missing value then error "NO_CHROME_TAB"
                        set t to tab targetTabIdx of targetWin
                        set u to URL of t
                        set ttl to title of t
                        ignoring case
                            repeat with badPat in \(badList)
                                if (u contains badPat) or (ttl contains badPat) then
                                    return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                                end if
                            end repeat
                        end ignoring
                        set active tab index of targetWin to targetTabIdx
                        return "OK" & us & (index of targetWin as text) & us & (targetTabIdx as text) & us & ((id of targetWin) as text) & us & ((id of t) as text) & us & u & us & ttl
                    end if
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    if tIdx > (count of tabs of window wIdx) then error "NO_CHROME_TAB"
                    set t to tab tIdx of window wIdx
                    set u to URL of t
                    set ttl to title of t
                    set active tab index of window wIdx to tIdx
                    return "OK" & us & (wIdx as text) & us & (tIdx as text) & us & ((id of window wIdx) as text) & us & ((id of t) as text) & us & u & us & ttl
                end tell
            end run
            """
        }
        return """
        on run argv
            set wIdx to (item 1 of argv) as integer
            set tIdx to (item 2 of argv) as integer
            set tIdStr to item 3 of argv
            set us to character id 31
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to missing value
                set targetTabIdx to 0
                if tIdStr is not "" and tIdStr is not "0" then
                    repeat with w in windows
                        repeat with k from 1 to (count of tabs of w)
                            if ((id of tab k of w) as text) = tIdStr then
                                set targetWin to w
                                set targetTabIdx to k
                                exit repeat
                            end if
                        end repeat
                        if targetWin is not missing value then exit repeat
                    end repeat
                    if targetWin is missing value then error "NO_CHROME_TAB"
                    set t to tab targetTabIdx of targetWin
                    set u to URL of t
                    set ttl to title of t
                    ignoring case
                        repeat with badPat in \(badList)
                            if (u contains badPat) or (ttl contains badPat) then
                                return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                            end if
                        end repeat
                    end ignoring
                    set winId to (id of targetWin) as text
                    set tabId to (id of t) as text
                    set active tab index of targetWin to targetTabIdx
                    set index of targetWin to 1
                    activate
                    return "OK" & us & "1" & us & (targetTabIdx as text) & us & winId & us & tabId & us & u & us & ttl
                end if
                if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                if tIdx > (count of tabs of window wIdx) then error "NO_CHROME_TAB"
                set t to tab tIdx of window wIdx
                set u to URL of t
                set ttl to title of t
                set winId to (id of window wIdx) as text
                set tabId to (id of t) as text
                set active tab index of window wIdx to tIdx
                set index of window wIdx to 1
                activate
                return "OK" & us & "1" & us & (tIdx as text) & us & winId & us & tabId & us & u & us & ttl
            end tell
        end run
        """
    }

    public func focusTab(
        windowIndex: Int?,
        tabIndex: Int?,
        tabId: Int? = nil,
        urlContains: String?,
        background: Bool = false
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)

        // Fast single-Apple-Event path when tab_id is provided directly.
        if let tid = tabId, (urlContains ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let script = ChromeBridge.focusTabScript(background: background)
            let res = try runAppleScript(script, args: ["0", "0", String(tid)], timeoutSec: 5.0)
            if res.exitCode != 0 {
                throw mapAppleScriptError(res.stderr)
            }
            let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                .split(separator: Character(UnicodeScalar(31)), maxSplits: 6, omittingEmptySubsequences: false)
                .map(String.init)
            if parts.first == "PRECHECK_SENSITIVE" {
                throw CUError(.needsHuman, "Matched Chrome tab is restricted or sensitive; focus skipped.")
            }
            if parts.first == "OK", parts.count >= 7 {
                let wIdx = ChromeBridge.parseAppleScriptInt(parts[1]) ?? 1
                let tIdx = ChromeBridge.parseAppleScriptInt(parts[2]) ?? 1
                let wid = ChromeBridge.parseAppleScriptInt(parts[3])
                let resolvedTid = ChromeBridge.parseAppleScriptInt(parts[4]) ?? tid
                let targetURL = parts[5]
                let targetTitle = parts[6]
                try enforceTabSafety(title: targetTitle, url: targetURL)
                var out: [String: Any] = [
                    "ok": true,
                    "action": "focus_tab",
                    "backend": "apple_events",
                    "background": background,
                    "window_index": wIdx,
                    "tab_index": tIdx,
                    "tab_id": resolvedTid,
                    "url": targetURL,
                    "title": targetTitle
                ]
                if let wid { out["chrome_window_id"] = wid }
                return out
            }
        }

        let current = try tabs()
        let backend = current["backend"] as? String ?? "apple_events"
        guard let list = current["tabs"] as? [[String: Any]], !list.isEmpty else {
            throw CUError(.outOfScope, "No open Chrome tabs found.")
        }

        var matched: [String: Any]?
        if let tid = tabId {
            matched = list.first { ($0["tab_id"] as? Int) == tid }
        } else if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !needle.isEmpty {
            matched = list.first { item in
                if (item["restricted"] as? Bool) == true { return false }
                let u = (item["url"] as? String ?? "").lowercased()
                let t = (item["title"] as? String ?? "").lowercased()
                return u.contains(needle) || t.contains(needle)
            }
        } else if let wIdx = windowIndex, let tIdx = tabIndex {
            matched = list.first {
                ($0["window_index"] as? Int) == wIdx && ($0["tab_index"] as? Int) == tIdx
            }
        } else if let tIdx = tabIndex {
            matched = list.first { ($0["tab_index"] as? Int) == tIdx }
        } else {
            throw CUError(.invalidParams, "focus_tab requires tab_id, tab_index, (window_index + tab_index), or url_contains.")
        }

        guard let target = matched else {
            throw CUError(.outOfScope, "No accessible Chrome tab matched focus criteria.")
        }
        if (target["restricted"] as? Bool) == true {
            throw CUError(.needsHuman, "Matched Chrome tab is restricted or sensitive; focus skipped.")
        }

        let targetURL = target["url"] as? String ?? ""
        if case .failure(let err) = ChromeBridge.validateTargetURL(targetURL) {
            throw err
        }

        if backend == "cdp" {
            if let targetId = target["cdp_id"] as? String, !targetId.isEmpty, activateCDPTab(id: targetId) {
                return [
                    "ok": true,
                    "action": "focus_tab",
                    "backend": "cdp",
                    "cdp_id": targetId,
                    "url": targetURL,
                    "title": target["title"] as? String ?? ""
                ]
            }
            throw CUError(.needsPermission, "Chrome tab discovery fell back to CDP; cannot focus via Apple Events without Automation permission.")
        }

        guard let wIdx = target["window_index"] as? Int,
              let tIdx = target["tab_index"] as? Int else {
            throw CUError(.outOfScope, "Tab descriptor missing Chrome window_index/tab_index.")
        }
        let resolvedTabId = (target["tab_id"] as? Int) ?? tabId ?? 0

        let script = ChromeBridge.focusTabScript(background: background)
        let res = try runAppleScript(script, args: [String(wIdx), String(tIdx), String(resolvedTabId)], timeoutSec: 5.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        var out: [String: Any] = [
            "ok": true,
            "action": "focus_tab",
            "backend": "apple_events",
            "background": background,
            "window_index": wIdx,
            "tab_index": tIdx,
            "url": targetURL,
            "title": target["title"] as? String ?? ""
        ]
        if resolvedTabId > 0 { out["tab_id"] = resolvedTabId }
        if let wid = target["chrome_window_id"] as? Int { out["chrome_window_id"] = wid }
        return out
    }

    public static func jsNavigateExpression(for url: String) -> String {
        let jsonLiteral: String
        if let data = try? JSONSerialization.data(withJSONObject: [url], options: [.fragmentsAllowed]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.hasPrefix("["), arrStr.hasSuffix("]") {
            jsonLiteral = String(arrStr.dropFirst().dropLast())
        } else {
            let escaped = url
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            jsonLiteral = "\"\(escaped)\""
        }
        return "(function(){setTimeout(function(){window.location.assign(\(jsonLiteral));},0);return 'OK';})()"
    }

    public static func shouldFallbackDirectAEExec(osStatus: Int32) -> Bool {
        return osStatus != -1712 // errAETimeout: JS was already delivered; never blindly re-run via AppleScript
    }

    public static func serializeEvalArgs(_ evalArgs: Any, maxBytes: Int = 131_072) throws -> String {
        guard JSONSerialization.isValidJSONObject([evalArgs]) else {
            throw CUError(.invalidParams, "cu_chrome(action:'eval') args must be valid JSON.")
        }
        let data = try JSONSerialization.data(withJSONObject: [evalArgs], options: [.fragmentsAllowed])
        guard let arrStr = String(data: data, encoding: .utf8),
              arrStr.hasPrefix("["), arrStr.hasSuffix("]") else {
            throw CUError(.invalidParams, "Failed to serialize cu_chrome(action:'eval') args to JSON.")
        }
        let escaped = String(arrStr.dropFirst().dropLast())
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        guard escaped.utf8.count <= maxBytes else {
            throw CUError(.invalidParams, "cu_chrome(action:'eval') args exceeds \(maxBytes) byte limit.")
        }
        return escaped
    }

    public static func normalizedNavigationURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased() else {
            return trimmed.lowercased()
        }
        comps.scheme = scheme
        comps.host = host
        if (scheme == "http" && comps.port == 80) || (scheme == "https" && comps.port == 443) {
            comps.port = nil
        }
        if comps.path.isEmpty {
            comps.path = "/"
        }
        return comps.string ?? trimmed.lowercased()
    }

    public static func isNavigationReady(curURL: String, preURL: String, targetURL: String) -> Bool {
        let normCur = normalizedNavigationURL(curURL)
        let normPre = normalizedNavigationURL(preURL)
        if normCur != normPre {
            return true
        }
        return normalizedNavigationURL(targetURL) == normPre
    }

    public static func shouldSkipChromeSendToBack(liveFrontmostBundleId: String?) -> Bool {
        guard let bid = liveFrontmostBundleId, !bid.isEmpty else { return false }
        return bid.lowercased() != "com.google.chrome"
    }

    public static func newTabScript(background: Bool) -> String {
        if background {
            return #"""
            on run argv
                set targetUrl to item 1 of argv
                set wIdx to (item 2 of argv) as integer
                set skipDelay to false
                if (count of argv) >= 3 and (item 3 of argv) is "1" then set skipDelay to true
                set prefWinId to ""
                if (count of argv) >= 4 then set prefWinId to item 4 of argv
                tell application "Google Chrome"
                    set prevWinId to ""
                    if (count of windows) >= 1 then
                        set prevWinId to (id of front window) as text
                    end if
                    set createdWin to false
                    if (count of windows) = 0 then
                        set targetWin to make new window
                        set createdWin to true
                    else if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    else
                        set foundPref to false
                        if prefWinId is not "" then
                            repeat with w in windows
                                if ((id of w) as text) = prefWinId then
                                    set targetWin to w
                                    set foundPref to true
                                    exit repeat
                                end if
                            end repeat
                        end if
                        if not foundPref then
                            if (count of windows) > 1 and frontmost then
                                set targetWin to window 2
                            else
                                set targetWin to front window
                            end if
                        end if
                    end if
                    set origTabIdx to active tab index of targetWin
                    if createdWin then
                        set newTab to active tab of targetWin
                        set URL of newTab to targetUrl
                        set newIdx to active tab index of targetWin
                    else
                        set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                        set newIdx to count of tabs of targetWin
                        set active tab index of targetWin to origTabIdx
                    end if
                    set winId to (id of targetWin) as text
                    set tabId to (id of newTab) as text
                    if prevWinId is not "" and winId is not prevWinId then
                        repeat with w in windows
                            if ((id of w) as text) = prevWinId then
                                try
                                    set index of w to 1
                                end try
                                exit repeat
                            end if
                        end repeat
                    end if
                    set actualWinIdx to index of targetWin
                    repeat with w in windows
                        if ((id of w) as text) = winId then
                            set actualWinIdx to index of w
                            exit repeat
                        end if
                    end repeat
                    set us to character id 31
                    if not skipDelay then delay 0.08
                    return (actualWinIdx as text) & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId & us & (createdWin as text)
                end tell
            end run
            """#
        }
        return #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set skipDelay to false
            if (count of argv) >= 3 and (item 3 of argv) is "1" then set skipDelay to true
            tell application "Google Chrome"
                set createdWin to false
                if (count of windows) = 0 then
                    set targetWin to make new window
                    set createdWin to true
                else
                    set targetWin to front window
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                end if
                if createdWin then
                    set newTab to active tab of targetWin
                    set URL of newTab to targetUrl
                    set newIdx to active tab index of targetWin
                else
                    set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                    set newIdx to count of tabs of targetWin
                    set active tab index of targetWin to newIdx
                end if
                set winId to (id of targetWin) as text
                set tabId to (id of newTab) as text
                set index of targetWin to 1
                activate
                set us to character id 31
                if not skipDelay then delay 0.08
                set outTitle to ""
                set outUrl to targetUrl
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tabId then
                            set outTitle to title of tItem
                            set outUrl to URL of tItem
                            exit repeat
                        end if
                    end repeat
                    if outTitle is not "" then exit repeat
                end repeat
                return "1" & us & (newIdx as text) & us & outTitle & us & outUrl & us & winId & us & tabId & us & (createdWin as text)
            end tell
        end run
        """#
    }

    public static func newWindowScript(background: Bool) -> String {
        if background {
            return #"""
            on run argv
                set targetUrl to item 1 of argv
                set skipDelay to false
                if (count of argv) >= 2 and (item 2 of argv) is "1" then set skipDelay to true
                tell application "Google Chrome"
                    set wCountBefore to count of windows
                    set prevWinId to ""
                    if wCountBefore >= 1 then
                        set prevWinId to (id of front window) as text
                    end if
                    set newWin to make new window
                    set newTab to active tab of newWin
                    set URL of newTab to targetUrl
                    set winId to (id of newWin) as text
                    set tabId to (id of newTab) as text
                    if prevWinId is not "" then
                        repeat with w in windows
                            if ((id of w) as text) = prevWinId then
                                try
                                    set index of w to 1
                                end try
                                exit repeat
                            end if
                        end repeat
                    end if
                    set actualWinIdx to index of newWin
                    repeat with w in windows
                        if ((id of w) as text) = winId then
                            set actualWinIdx to index of w
                            exit repeat
                        end if
                    end repeat
                    set newIdx to active tab index of newWin
                    set us to character id 31
                    if not skipDelay then delay 0.08
                    return (actualWinIdx as text) & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId
                end tell
            end run
            """#
        }
        return #"""
        on run argv
            set targetUrl to item 1 of argv
            set skipDelay to false
            if (count of argv) >= 2 and (item 2 of argv) is "1" then set skipDelay to true
            tell application "Google Chrome"
                set newWin to make new window
                set newTab to active tab of newWin
                set URL of newTab to targetUrl
                set index of newWin to 1
                activate
                set newIdx to active tab index of newWin
                set winId to (id of newWin) as text
                set tabId to (id of newTab) as text
                set us to character id 31
                if not skipDelay then delay 0.08
                return "1" & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId
            end tell
        end run
        """#
    }

    public static func sendWindowToBackScript() -> String {
        return #"""
        on run argv
            set chromeWinIdStr to item 1 of argv
            set tabIdStr to item 2 of argv
            set wIdx to (item 3 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to missing value
                if chromeWinIdStr is not "" then
                    repeat with w in windows
                        if ((id of w) as text) = chromeWinIdStr then
                            set targetWin to w
                            exit repeat
                        end if
                    end repeat
                end if
                if targetWin is missing value and tabIdStr is not "" then
                    repeat with w in windows
                        try
                            set matchedTab to tab id tabIdStr of w
                            set targetWin to w
                            exit repeat
                        end try
                    end repeat
                    if targetWin is missing value then
                        repeat with w in windows
                            repeat with t in tabs of w
                                if ((id of t) as text) = tabIdStr then
                                    set targetWin to w
                                    exit repeat
                                end if
                            end repeat
                            if targetWin is not missing value then exit repeat
                        end repeat
                    end if
                end if
                if targetWin is missing value then
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    else
                        set targetWin to front window
                    end if
                end if
                set targetWinId to (id of targetWin) as text
                set targetIdx to index of targetWin
                set us to character id 31
                if targetIdx > 1 then
                    return "ALREADY_BACKGROUND" & us & targetWinId & us & (targetIdx as text)
                end if
                if (count of windows) >= 2 then
                    set behindWin to window 2
                    set promotedId to (id of behindWin) as text
                    set index of window 2 to 1
                    return "TUCKED_BEHIND_CHROME_WINDOW" & us & targetWinId & us & promotedId
                end if
                return "ONLY_CHROME_WINDOW" & us & targetWinId & us & "1"
            end tell
        end run
        """#
    }

    private static func restoreFrontAppIfChromeStoleFocus(
        _ prev: NSRunningApplication?,
        pollMs: Int = 0
    ) {
        guard let prev, !prev.isTerminated, prev.bundleIdentifier != "com.google.Chrome" else { return }
        if AXEngine.liveFrontmostApp()?.bundleIdentifier == "com.google.Chrome" {
            _ = prev.activate()
            return
        }
        guard pollMs > 0 else { return }
        let deadline = Date().addingTimeInterval(Double(pollMs) / 1000.0)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
            if AXEngine.liveFrontmostApp()?.bundleIdentifier == "com.google.Chrome" {
                _ = prev.activate()
                return
            }
        }
    }

    public func sendWindowToBack(
        chromeWindowId: Int? = nil,
        tabId: Int? = nil,
        windowIndex: Int? = nil,
        fallbackPromoteApp: (() -> [String: Any])? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: nil, tabId: tabId)
        if let cw = chromeWindowId, cw < 1 {
            throw CUError(.invalidParams, "chrome_window_id must be >= 1 (got \(cw)).")
        }
        let prevFrontApp = AXEngine.liveFrontmostApp()
        if ChromeBridge.shouldSkipChromeSendToBack(liveFrontmostBundleId: prevFrontApp?.bundleIdentifier) {
            var out: [String: Any] = [
                "ok": true,
                "action": "send_to_back",
                "tucked": false,
                "already_background": true,
                "reason": "already_behind_other_app"
            ]
            if let cw = chromeWindowId { out["chrome_window_id"] = cw }
            return out
        }
        defer {
            ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 0)
        }
        let cwStr = chromeWindowId.map(String.init) ?? ""
        let tidStr = tabId.map(String.init) ?? ""
        let wIdxVal = windowIndex ?? 0
        let res = try runAppleScript(
            ChromeBridge.sendWindowToBackScript(),
            args: [cwStr, tidStr, String(wIdxVal)],
            timeoutSec: 4.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 2, omittingEmptySubsequences: false)
            .map(String.init)
        let status = parts.count > 0 ? parts[0] : ""
        let winIdInt = parts.count > 1 ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil
        let thirdVal = parts.count > 2 ? parts[2] : ""

        switch status {
        case "ALREADY_BACKGROUND":
            var out: [String: Any] = [
                "ok": true,
                "action": "send_to_back",
                "tucked": false,
                "already_background": true,
                "reason": "already_background"
            ]
            if let w = winIdInt { out["chrome_window_id"] = w }
            return out
        case "TUCKED_BEHIND_CHROME_WINDOW":
            var out: [String: Any] = [
                "ok": true,
                "action": "send_to_back",
                "tucked": true,
                "already_background": false,
                "reason": "tucked_behind_chrome_window"
            ]
            if let w = winIdInt { out["chrome_window_id"] = w }
            if let p = ChromeBridge.parseAppleScriptInt(thirdVal) { out["promoted_chrome_window_id"] = p }
            return out
        case "ONLY_CHROME_WINDOW":
            if AXEngine.liveFrontmostApp()?.bundleIdentifier != "com.google.Chrome" {
                var out: [String: Any] = [
                    "ok": true,
                    "action": "send_to_back",
                    "tucked": false,
                    "already_background": true,
                    "reason": "already_behind_other_app"
                ]
                if let w = winIdInt { out["chrome_window_id"] = w }
                return out
            }
            if let fallback = fallbackPromoteApp {
                var merged = fallback()
                merged["ok"] = true
                merged["action"] = "send_to_back"
                if let w = winIdInt { merged["chrome_window_id"] = w }
                return merged
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "send_to_back",
                "tucked": false,
                "already_background": false,
                "reason": "no_other_window"
            ]
            if let w = winIdInt { out["chrome_window_id"] = w }
            return out
        default:
            throw CUError(.actionFailed, "Unexpected send_to_back response: \(status)")
        }
    }

    private func waitForTabReady(
        tabId: Int?,
        windowIndex: Int?,
        tabIndex: Int?,
        targetURL: String,
        preURL: String?,
        initialTitle: String,
        initialURL: String,
        timeoutMs: Int
    ) throws -> (ready: Bool, title: String, url: String) {
        let boundedMs = max(500, min(30_000, timeoutMs))
        let deadline = Date().addingTimeInterval(Double(boundedMs) / 1000.0)
        var finalTitle = initialTitle
        var finalURL = initialURL
        var pollSec = 0.03

        while Date() < deadline {
            do {
                let chk = try executeAtomicJS(
                    "JSON.stringify({ ready: document.readyState, path: location.pathname, url: location.href, title: document.title })",
                    windowIndex: tabId == nil ? windowIndex : nil,
                    tabIndex: tabId == nil ? tabIndex : nil,
                    tabId: tabId
                )
                if let data = chk.payload.data(using: .utf8),
                   let obj = JSONCodec.parseObject(data) {
                    let rdy = (obj["ready"] as? String) ?? ""
                    let curURL = (obj["url"] as? String) ?? chk.url
                    let curTitle = (obj["title"] as? String) ?? chk.title
                    finalTitle = curTitle
                    finalURL = curURL

                    let lowerURL = curURL.lowercased()
                    let isRealHTTP = (lowerURL.hasPrefix("http://") || lowerURL.hasPrefix("https://"))
                        && !lowerURL.hasPrefix("chrome-error://")
                    if rdy == "complete" && isRealHTTP {
                        if let preURL {
                            // Wait until the browser leaves preURL (handles async setTimeout navigation),
                            // or accept immediately for explicit same-URL reloads.
                            if ChromeBridge.isNavigationReady(curURL: curURL, preURL: preURL, targetURL: targetURL) {
                                return (true, finalTitle, finalURL)
                            }
                        } else {
                            // For new_tab/new_window: accept any completed non-blank http(s) page (handles HTTP redirects cleanly)
                            return (true, finalTitle, finalURL)
                        }
                    }
                }
            } catch let err as CUError {
                // Never swallow security, human-handoff, or out-of-scope errors during wait_ready!
                if err.code == .needsHuman || err.code == .deniedApp || err.code == .outOfScope || err.code == .modalSheetOpen {
                    throw err
                }
            } catch {
                // Transient JS execution miss while tab initializes; keep polling until deadline.
            }
            Thread.sleep(forTimeInterval: pollSec)
            pollSec = min(0.08, pollSec + 0.02)
        }
        return (false, finalTitle, finalURL)
    }

    public func ensureChromeLaunched(background: Bool) {
        let running = Self.runningGUIChromeApps()
        guard running.isEmpty else { return }
        let prevFrontApp: NSRunningApplication? = background ? AXEngine.liveFrontmostApp() : nil
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = background ? ["-g", "-b", "com.google.Chrome"] : ["-b", "com.google.Chrome"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            let apps = Self.runningGUIChromeApps()
            if let app = apps.first, app.isFinishedLaunching {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if background {
            ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 200)
        }
    }

    public func newTab(
        url: String,
        windowIndex: Int? = nil,
        background: Bool = true,
        waitReady: Bool = false,
        timeoutMs: Int = 8000,
        preferredWindowId: Int? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: nil, tabId: nil)
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        ensureChromeLaunched(background: background)
        let prevFrontApp: NSRunningApplication? = background ? AXEngine.liveFrontmostApp() : nil
        defer {
            if background {
                ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 0)
            }
        }

        let wIdx = windowIndex ?? 0
        let skipDelayStr = waitReady ? "1" : "0"
        let prefWinStr = preferredWindowId.map { String($0) } ?? ""
        let res = try runAppleScript(
            ChromeBridge.newTabScript(background: background),
            args: [url, String(wIdx), skipDelayStr, prefWinStr],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        if background {
            ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 120)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 6, omittingEmptySubsequences: false)
            .map(String.init)
        let resolvedWIdx = (parts.count > 0 ? ChromeBridge.parseAppleScriptInt(parts[0]) : nil) ?? (windowIndex ?? 1)
        let newIdx = (parts.count > 1 ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil) ?? 1
        var finalTitle = parts.count > 2 ? parts[2] : ""
        var finalURL = parts.count > 3 ? parts[3] : url
        let resolvedWinId = parts.count > 4 ? ChromeBridge.parseAppleScriptInt(parts[4]) : nil
        let resolvedTabId = parts.count > 5 ? ChromeBridge.parseAppleScriptInt(parts[5]) : nil
        let createdWindow = parts.count > 6 ? (parts[6].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true") : false
        if let rw = resolvedWinId, let rt = resolvedTabId {
            cacheTabWindow(tabId: rt, chromeWindowId: rw)
        }

        var readySatisfied = !waitReady
        if waitReady {
            do {
                let wr = try waitForTabReady(
                    tabId: resolvedTabId,
                    windowIndex: resolvedWIdx,
                    tabIndex: newIdx,
                    targetURL: url,
                    preURL: nil,
                    initialTitle: finalTitle,
                    initialURL: finalURL,
                    timeoutMs: timeoutMs
                )
                readySatisfied = wr.ready
                finalTitle = wr.title
                finalURL = wr.url
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        if !finalURL.isEmpty {
            do {
                try enforceTabSafety(title: finalTitle, url: finalURL)
            } catch let err as CUError {
                // Close newly opened tab only if it redirected to a hard-denied URL; leave .needsHuman open for human handoff.
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "new_tab",
            "window_index": resolvedWIdx,
            "tab_index": newIdx,
            "created_window": createdWindow,
            "background": background,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    public func newWindow(
        url: String,
        background: Bool = true,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        ensureChromeLaunched(background: background)
        let prevFrontApp: NSRunningApplication? = background ? AXEngine.liveFrontmostApp() : nil
        defer {
            if background {
                ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 0)
            }
        }

        let skipDelayStr = waitReady ? "1" : "0"
        let res = try runAppleScript(
            ChromeBridge.newWindowScript(background: background),
            args: [url, skipDelayStr],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        if background {
            ChromeBridge.restoreFrontAppIfChromeStoleFocus(prevFrontApp, pollMs: 250)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 5, omittingEmptySubsequences: false)
            .map(String.init)
        let resolvedWIdx = (parts.count > 0 ? ChromeBridge.parseAppleScriptInt(parts[0]) : nil) ?? 1
        let newIdx = (parts.count > 1 ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil) ?? 1
        var finalTitle = parts.count > 2 ? parts[2] : ""
        var finalURL = parts.count > 3 ? parts[3] : url
        let resolvedWinId = parts.count > 4 ? ChromeBridge.parseAppleScriptInt(parts[4]) : nil
        let resolvedTabId = parts.count > 5 ? ChromeBridge.parseAppleScriptInt(parts[5]) : nil
        if let rw = resolvedWinId, let rt = resolvedTabId {
            cacheTabWindow(tabId: rt, chromeWindowId: rw)
        }

        var readySatisfied = !waitReady
        if waitReady {
            do {
                let wr = try waitForTabReady(
                    tabId: resolvedTabId,
                    windowIndex: resolvedWIdx,
                    tabIndex: newIdx,
                    targetURL: url,
                    preURL: nil,
                    initialTitle: finalTitle,
                    initialURL: finalURL,
                    timeoutMs: timeoutMs
                )
                readySatisfied = wr.ready
                finalTitle = wr.title
                finalURL = wr.url
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        if !finalURL.isEmpty {
            do {
                try enforceTabSafety(title: finalTitle, url: finalURL)
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "new_window",
            "window_index": resolvedWIdx,
            "tab_index": newIdx,
            "created_window": true,
            "background": background,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    public static func navigateScript() -> String {
        #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            set skipDelay to false
            if (count of argv) >= 6 and (item 6 of argv) is "1" then set skipDelay to true
            set jsNavExpr to ""
            if (count of argv) >= 7 then set jsNavExpr to item 7 of argv
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set prevFrontWinId to (id of front window) as text
                set targetWin to front window
                set targetTab to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        try
                            set targetTab to tab id tIdStr of w
                            set targetWin to w
                            set foundTab to true
                            exit repeat
                        end try
                    end repeat
                    if not foundTab then
                        repeat with w in windows
                            repeat with tItem in tabs of w
                                if ((id of tItem) as text) = tIdStr then
                                    set targetWin to w
                                    set targetTab to tItem
                                    set foundTab to true
                                    exit repeat
                                end if
                            end repeat
                            if foundTab then exit repeat
                        end repeat
                    end if
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set targetTab to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set targetTab to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of targetTab) as text
                set preUrl to URL of targetTab
                if expNeedle is not "" then
                    ignoring case
                        if preUrl does not contain expNeedle then error "EXPECTED_URL_MISMATCH"
                    end ignoring
                end if
                set us to character id 31
                set jsNavigated to false
                if jsNavExpr is not "" then
                    ignoring case
                        set isHttpPre to (preUrl starts with "http://") or (preUrl starts with "https://")
                    end ignoring
                    if isHttpPre then
                        try
                            execute targetTab javascript jsNavExpr
                            set jsNavigated to true
                        end try
                    end if
                end if
                if not jsNavigated then
                    set URL of targetTab to targetUrl
                    if prevFrontWinId is not "" and matchedWinId is not prevFrontWinId then
                        repeat with w in windows
                            if ((id of w) as text) = prevFrontWinId then
                                try
                                    set index of w to 1
                                end try
                                exit repeat
                            end if
                        end repeat
                    end if
                end if
                if not skipDelay then delay 0.08
                set outTitle to ""
                set outUrl to targetUrl
                set foundAfter to false
                try
                    set tAfter to tab id matchedTabId of targetWin
                    set outTitle to title of tAfter
                    set outUrl to URL of tAfter
                    set matchedWinId to (id of targetWin) as text
                    set foundAfter to true
                end try
                if not foundAfter then
                    repeat with w in windows
                        try
                            set tAfter to tab id matchedTabId of w
                            set outTitle to title of tAfter
                            set outUrl to URL of tAfter
                            set matchedWinId to (id of w) as text
                            set foundAfter to true
                            exit repeat
                        end try
                    end repeat
                end if
                if not foundAfter then
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = matchedTabId then
                                set outTitle to title of tItem
                                set outUrl to URL of tItem
                                set matchedWinId to (id of w) as text
                                set foundAfter to true
                                exit repeat
                            end if
                        end repeat
                        if foundAfter then exit repeat
                    end repeat
                end if
                return outTitle & us & outUrl & us & matchedTabId & us & matchedWinId & us & preUrl
            end tell
        end run
        """#
    }

    public func navigate(
        url: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let wIdx = windowIndex ?? 0
        let tIdx = tabIndex ?? 0
        let tId = tabId ?? 0
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let skipDelayStr = waitReady ? "1" : "0"

        var finalTitle = ""
        var finalURL = url
        var resolvedTabId: Int? = tabId
        var resolvedWinId: Int? = nil
        var preURL: String? = nil
        var navigatedDirect = false

        if tId > 0, let winId = cachedWindowId(forTabId: tId), let pid = resolveDirectChromePid() {
            let t0 = CFAbsoluteTimeGetCurrent()
            var urlPtr: UnsafeMutablePointer<CChar>?
            var titlePtr: UnsafeMutablePointer<CChar>?
            var infoStatus: Int32 = 0
            let infoRC = tandem_ae_chrome_get_tab_info(pid, Int64(winId), Int64(tId), 4000, &urlPtr, &titlePtr, &infoStatus)
            let curURL = urlPtr.map { String(cString: $0) } ?? ""
            let curTitle = titlePtr.map { String(cString: $0) } ?? ""
            if let urlPtr { tandem_fast_free(urlPtr) }
            if let titlePtr { tandem_fast_free(titlePtr) }
            if infoRC == 0 {
                if !expNeedle.isEmpty && !curURL.lowercased().contains(expNeedle.lowercased()) {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(.outOfScope, "Resolved Chrome tab URL '\(curURL)' did not match expected_url_contains '\(expNeedle)'.")
                }
                var navRC: Int32 = -1
                var execStatus: Int32 = 0
                let lowerCurURL = curURL.lowercased()
                if lowerCurURL.hasPrefix("http://") || lowerCurURL.hasPrefix("https://") {
                    let jsNav = ChromeBridge.jsNavigateExpression(for: url)
                    var outPtr: UnsafeMutablePointer<CChar>?
                    navRC = jsNav.withCString { jsPtr in
                        tandem_ae_chrome_exec_js(pid, Int64(winId), Int64(tId), jsPtr, 2000, &outPtr, &execStatus)
                    }
                    if let outPtr { tandem_fast_free(outPtr) }
                }
                if navRC != 0 && !ChromeBridge.shouldFallbackDirectAEExec(osStatus: execStatus) {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(
                        .actionFailed,
                        "Chrome JS navigation timed out (direct_ae errAETimeout -1712; navigation status uncertain — not re-running via AppleScript to avoid duplicate navigation).",
                        details: ["dispatch_status": "uncertain", "osstatus": Int(execStatus), "backend": "direct_ae"]
                    )
                }
                if navRC != 0 {
                    var navStatus: Int32 = 0
                    navRC = url.withCString { uPtr in
                        tandem_ae_chrome_set_url(pid, Int64(winId), Int64(tId), uPtr, 5000, &navStatus)
                    }
                }
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                if navRC == 0 {
                    setLastAppleScriptBackend("direct_ae")
                    preURL = curURL
                    finalTitle = curTitle
                    finalURL = url
                    resolvedTabId = tId
                    resolvedWinId = winId
                    navigatedDirect = true
                } else {
                    invalidateTabWindow(tabId: tId)
                }
            } else {
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                invalidateTabWindow(tabId: tId)
            }
        }

        if !navigatedDirect {
            let jsNav = ChromeBridge.jsNavigateExpression(for: url)
            let res = try runAppleScript(ChromeBridge.navigateScript(), args: [url, String(wIdx), String(tIdx), String(tId), expNeedle, skipDelayStr, jsNav], timeoutSec: 6.0)
            if res.exitCode != 0 {
                throw mapAppleScriptError(res.stderr)
            }
            let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                .split(separator: Character(UnicodeScalar(31)), maxSplits: 4, omittingEmptySubsequences: false)
                .map(String.init)
            finalTitle = parts.count > 0 ? parts[0] : ""
            finalURL = parts.count > 1 ? parts[1] : url
            resolvedTabId = (parts.count > 2 ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil) ?? tabId
            resolvedWinId = parts.count > 3 ? ChromeBridge.parseAppleScriptInt(parts[3]) : nil
            preURL = parts.count > 4 ? parts[4] : nil
            if let rt = resolvedTabId, let rw = resolvedWinId {
                cacheTabWindow(tabId: rt, chromeWindowId: rw)
            }
        }

        var readySatisfied = !waitReady
        if waitReady {
            let wr = try waitForTabReady(
                tabId: resolvedTabId,
                windowIndex: windowIndex,
                tabIndex: tabIndex,
                targetURL: url,
                preURL: preURL,
                initialTitle: finalTitle,
                initialURL: finalURL,
                timeoutMs: timeoutMs
            )
            readySatisfied = wr.ready
            finalTitle = wr.title
            finalURL = wr.url
        }

        // Post-redirect gate: catch redirects into internal chrome:// or credential/login pages.
        if !finalURL.isEmpty {
            try enforceTabSafety(title: finalTitle, url: finalURL)
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "navigate",
            "window_index": windowIndex as Any,
            "tab_index": tabIndex as Any,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    // MARK: - Safe Tab & Window Closing

    public static func closeTabScript() -> String {
        #"""
        on run argv
            set tIdStr to item 1 of argv
            set expectedHost to item 2 of argv
            set checkViewing to (item 3 of argv) is "1"
            set skipHostCheck to (item 4 of argv) is "1"
            tell application "Google Chrome"
                if (count of windows) = 0 then return "ALREADY_CLOSED" & (character id 31) & ""
                set matchedWinId to ""
                set curUrl to ""
                set foundTab to false
                repeat with w in windows
                    set wIdCandidate to (id of w) as text
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            set matchedWinId to wIdCandidate
                            set curUrl to URL of tItem
                            set foundTab to true
                            exit repeat
                        end if
                    end repeat
                    if foundTab then exit repeat
                end repeat
                if not foundTab then return "ALREADY_CLOSED" & (character id 31) & ""
                set us to character id 31
                if checkViewing and frontmost then
                    if ((id of (active tab of front window)) as text) = tIdStr then
                        return "SKIPPED_USER_VIEWING" & us & curUrl
                    end if
                end if
                if (not skipHostCheck) and expectedHost is not "" then
                    ignoring case
                        if (curUrl is not "") and (curUrl is not "about:blank") and (curUrl is not "chrome://newtab/") and (curUrl does not contain expectedHost) then
                            return "SKIPPED_USER_NAVIGATED" & us & curUrl
                        end if
                    end ignoring
                end if
                set closedAttempted to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            try
                                close tItem
                            on error
                            end try
                            set closedAttempted to true
                            exit repeat
                        end if
                    end repeat
                    if closedAttempted then exit repeat
                end repeat
                set stillExists to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            set stillExists to true
                            exit repeat
                        end if
                    end repeat
                    if stillExists then exit repeat
                end repeat
                if stillExists then
                    return "CLOSE_BLOCKED" & us & curUrl
                end if
                return "CLOSED" & us & curUrl
            end tell
        end run
        """#
    }

    public static func closeTabsBatchScript() -> String {
        #"""
        on run argv
            set rs to character id 30
            set us to character id 31
            set outLines to ""
            tell application "Google Chrome"
                if (count of windows) = 0 then return ""
                repeat with pairStr in argv
                    set AppleScript's text item delimiters to "|"
                    set parts to text items of (pairStr as text)
                    set AppleScript's text item delimiters to ""
                    set tIdStr to item 1 of parts
                    set expHost to ""
                    if (count of parts) >= 2 then set expHost to item 2 of parts
                    set chkViewing to true
                    if (count of parts) >= 3 and (item 3 of parts) is "0" then set chkViewing to false
                    set isFront to frontmost
                    set frontActiveId to ""
                    if isFront and (count of windows) > 0 then
                        set frontActiveId to (id of (active tab of front window)) as text
                    end if
                    set foundTab to false
                    set curUrl to ""
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = tIdStr then
                                set curUrl to URL of tItem
                                set foundTab to true
                                exit repeat
                            end if
                        end repeat
                        if foundTab then exit repeat
                    end repeat
                    set lineOut to ""
                    if not foundTab then
                        set lineOut to tIdStr & us & "ALREADY_CLOSED" & us & ""
                    else
                        if chkViewing and isFront and frontActiveId = tIdStr then
                            set lineOut to tIdStr & us & "SKIPPED_USER_VIEWING" & us & curUrl
                        else
                            set hostOk to true
                            if expHost is not "" then
                                ignoring case
                                    if (curUrl is not "") and (curUrl is not "about:blank") and (curUrl is not "chrome://newtab/") and (curUrl does not contain expHost) then
                                        set hostOk to false
                                    end if
                                end ignoring
                            end if
                            if not hostOk then
                                set lineOut to tIdStr & us & "SKIPPED_USER_NAVIGATED" & us & curUrl
                            else
                                set closedAttempted to false
                                repeat with w in windows
                                    repeat with tItem in tabs of w
                                        if ((id of tItem) as text) = tIdStr then
                                            try
                                                close tItem
                                            on error
                                            end try
                                            set closedAttempted to true
                                            exit repeat
                                        end if
                                    end repeat
                                    if closedAttempted then exit repeat
                                end repeat
                                set stillExists to false
                                repeat with w in windows
                                    repeat with tItem in tabs of w
                                        if ((id of tItem) as text) = tIdStr then
                                            set stillExists to true
                                            exit repeat
                                        end if
                                    end repeat
                                    if stillExists then exit repeat
                                end repeat
                                if stillExists then
                                    set lineOut to tIdStr & us & "CLOSE_BLOCKED" & us & curUrl
                                else
                                    set lineOut to tIdStr & us & "CLOSED" & us & curUrl
                                end if
                            end if
                        end if
                    end if
                    if outLines is "" then
                        set outLines to lineOut
                    else
                        set outLines to outLines & rs & lineOut
                    end if
                end repeat
            end tell
            return outLines
        end run
        """#
    }

    public func resolveTabId(windowIndex: Int?, tabIndex: Int?) throws -> Int {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: nil)
        let wIdx = windowIndex ?? 0
        let tIdx = tabIndex ?? 0
        let script = #"""
        on run argv
            set wIdx to (item 1 of argv) as integer
            set tIdx to (item 2 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                if wIdx > 0 then
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    set targetWin to window wIdx
                end if
                if tIdx > 0 then
                    if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                    set t to tab tIdx of targetWin
                else
                    set t to active tab of targetWin
                end if
                return (id of t) as text
            end tell
        end run
        """#
        let res = try runAppleScript(script, args: [String(wIdx), String(tIdx)], timeoutSec: 4.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        guard let tid = ChromeBridge.parseAppleScriptInt(res.stdout) else {
            throw CUError(.outOfScope, "Could not resolve Chrome tab_id.")
        }
        return tid
    }

    public func closeTab(
        tabId: Int,
        expectedHost: String?,
        checkUserViewing: Bool,
        skipHostCheck: Bool = false
    ) throws -> (status: String, url: String) {
        try ChromeBridge.validatePositiveIndices(windowIndex: nil, tabIndex: nil, tabId: tabId)
        if !checkUserViewing, let winId = cachedWindowId(forTabId: tabId), let pid = resolveDirectChromePid() {
            let t0 = CFAbsoluteTimeGetCurrent()
            var urlPtr: UnsafeMutablePointer<CChar>?
            var infoStatus: Int32 = 0
            let infoRC = tandem_ae_chrome_get_tab_info(pid, Int64(winId), Int64(tabId), 3000, &urlPtr, nil, &infoStatus)
            let curURL = urlPtr.map { String(cString: $0) } ?? ""
            if let urlPtr { tandem_fast_free(urlPtr) }
            if infoRC == 0 {
                if !skipHostCheck, let exp = expectedHost, !exp.isEmpty,
                   ChromeBridge.normalizedHost(for: curURL) != exp {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    return ("SKIPPED_USER_NAVIGATED", curURL)
                }
                var closeStatus: Int32 = 0
                let closeRC = tandem_ae_chrome_close_tab(pid, Int64(winId), Int64(tabId), 3000, &closeStatus)
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                if closeRC == 0 {
                    invalidateTabWindow(tabId: tabId)
                    setLastAppleScriptBackend("direct_ae")
                    return ("CLOSED", curURL)
                }
                invalidateTabWindow(tabId: tabId)
            } else {
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                invalidateTabWindow(tabId: tabId)
            }
        }
        let res = try runAppleScript(
            ChromeBridge.closeTabScript(),
            args: [String(tabId), expectedHost ?? "", checkUserViewing ? "1" : "0", skipHostCheck ? "1" : "0"],
            timeoutSec: 4.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 1, omittingEmptySubsequences: false)
            .map(String.init)
        let status = parts.first ?? "CLOSED"
        let url = parts.count > 1 ? parts[1] : ""
        return (status, url)
    }

    public func closeOwnedTabsBatch(
        _ tabs: [(tabId: Int, expectedHost: String, checkUserViewing: Bool)],
        timeoutSec: Double = 2.0
    ) throws -> [(tabId: Int, status: String, url: String)] {
        guard !tabs.isEmpty else { return [] }
        let args = tabs.map { "\($0.tabId)|\($0.expectedHost)|\($0.checkUserViewing ? "1" : "0")" }
        let res = try runAppleScript(ChromeBridge.closeTabsBatchScript(), args: args, timeoutSec: timeoutSec)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let raw = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !raw.isEmpty else { return [] }
        let records = raw.split(separator: Character(UnicodeScalar(30)), omittingEmptySubsequences: true)
        var out: [(tabId: Int, status: String, url: String)] = []
        for rec in records {
            let parts = rec.split(separator: Character(UnicodeScalar(31)), maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, let tid = ChromeBridge.parseAppleScriptInt(parts[0]) else { continue }
            let status = parts[1]
            let url = parts.count > 2 ? parts[2] : ""
            out.append((tid, status, url))
        }
        return out
    }

    public func closeOwnedTabsBatch(
        _ tabs: [(tabId: Int, expectedHost: String)],
        checkUserViewing: Bool = true,
        timeoutSec: Double = 2.0
    ) throws -> [(tabId: Int, status: String, url: String)] {
        let expanded = tabs.map { ($0.tabId, $0.expectedHost, checkUserViewing) }
        return try closeOwnedTabsBatch(expanded, timeoutSec: timeoutSec)
    }

    public static func closeWindowAllowUnownedScript() -> String {
        #"""
        on run argv
            set winIdStr to item 1 of argv
            tell application "Google Chrome"
                set found to false
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then
                        set tabCount to count of tabs of w
                        try
                            close w
                        on error
                        end try
                        set found to true
                        exit repeat
                    end if
                end repeat
                if not found then return "ALREADY_CLOSED"
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then return "CLOSE_BLOCKED"
                end repeat
                return "WINDOW_CLOSED"
            end tell
        end run
        """#
    }

    public static func listWindowTabsScript() -> String {
        #"""
        on run argv
            set winIdStr to item 1 of argv
            tell application "Google Chrome"
                set found to false
                set outStr to ""
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then
                        set found to true
                        repeat with t in tabs of w
                            set tidText to (id of t) as text
                            if outStr is "" then
                                set outStr to tidText
                            else
                                set outStr to outStr & "," & tidText
                            end if
                        end repeat
                        exit repeat
                    end if
                end repeat
                if not found then return "ALREADY_CLOSED"
                return outStr
            end tell
        end run
        """#
    }

    public func closeWindow(
        chromeWindowId: Int,
        ownedTabIds: Set<Int>,
        expectedHostByTabId: [Int: String] = [:],
        allowUnowned: Bool,
        force: Bool = false
    ) throws -> [String: Any] {
        guard chromeWindowId > 0 else {
            throw CUError(.invalidParams, "chrome_window_id must be >= 1.")
        }
        if allowUnowned {
            let res = try runAppleScript(ChromeBridge.closeWindowAllowUnownedScript(), args: [String(chromeWindowId)], timeoutSec: 4.0)
            if res.exitCode != 0 {
                throw mapAppleScriptError(res.stderr)
            }
            let st = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return [
                "ok": st != "CLOSE_BLOCKED",
                "action": "close_window",
                "chrome_window_id": chromeWindowId,
                "window_closed": st == "WINDOW_CLOSED" || st == "ALREADY_CLOSED",
                "reason": st.lowercased(),
                "closed_tab_ids": [] as [Int],
                "kept_user_tab_count": 0
            ]
        }

        // Safe provenance mode: inspect all tabs in chromeWindowId; close ONLY owned tabs so user-added sibling tabs survive!
        let listRes = try runAppleScript(ChromeBridge.listWindowTabsScript(), args: [String(chromeWindowId)], timeoutSec: 4.0)
        if listRes.exitCode != 0 {
            throw mapAppleScriptError(listRes.stderr)
        }
        let rawList = listRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawList == "ALREADY_CLOSED" {
            return [
                "ok": true,
                "action": "close_window",
                "chrome_window_id": chromeWindowId,
                "window_closed": true,
                "reason": "already_closed",
                "closed_tab_ids": [] as [Int],
                "kept_user_tab_count": 0
            ]
        }
        let windowTabIds = rawList.split(separator: ",").compactMap { ChromeBridge.parseAppleScriptInt(String($0)) }
        let ownedInWindow = windowTabIds.filter { ownedTabIds.contains($0) }
        let unownedCount = windowTabIds.count - ownedInWindow.count
        if ownedInWindow.isEmpty && unownedCount > 0 {
            throw CUError(.outOfScope, "Chrome window \(chromeWindowId) contains only unowned user tabs. Pass allow_unowned: true to close it.")
        }

        let batchPairs = ownedInWindow.map { ($0, force ? "" : (expectedHostByTabId[$0] ?? "")) }
        let batch = try closeOwnedTabsBatch(batchPairs, checkUserViewing: !force, timeoutSec: 3.0)
        let closedIds = batch.filter { $0.status == "CLOSED" || $0.status == "ALREADY_CLOSED" }.map(\.tabId)
        let viewingTabs = batch.filter { $0.status == "SKIPPED_USER_VIEWING" }
        let navigatedTabs = batch.filter { $0.status == "SKIPPED_USER_NAVIGATED" }
        let blockedTabs = batch.filter { $0.status == "CLOSE_BLOCKED" }
        let anyNotClosed = !viewingTabs.isEmpty || !navigatedTabs.isEmpty || !blockedTabs.isEmpty
        var skippedDetails: [[String: Any]] = []
        for t in viewingTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "user_viewing"])
        }
        for t in navigatedTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "user_navigated"])
        }
        for t in blockedTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "close_blocked"])
        }
        let windowClosed = (unownedCount == 0 && !anyNotClosed)
        let reason: String = {
            if !viewingTabs.isEmpty { return "user_viewing" }
            if !navigatedTabs.isEmpty { return "user_navigated" }
            if !blockedTabs.isEmpty { return "close_blocked" }
            if unownedCount > 0 { return "window_kept_user_tabs" }
            return "window_closed"
        }()
        return [
            "ok": !anyNotClosed,
            "action": "close_window",
            "chrome_window_id": chromeWindowId,
            "window_closed": windowClosed,
            "reason": reason,
            "closed_tab_ids": closedIds,
            "skipped_tabs": skippedDetails,
            "kept_user_tab_count": unownedCount
        ]
    }

    /// Declarative postcondition specification for `cu_chrome` (`navigate`, `eval`, `upload_file`).
    public struct ChromeExpectSpec: Sendable {
        public let urlContains: String?
        public let titleContains: String?
        public let selectorExists: String?
        public let selectorAbsent: String?
        public let selectorCountSelector: String?
        public let selectorCountExact: Int?
        public let selectorCountMin: Int?
        public let selectorCountMax: Int?
        public let textContains: String?
        public let textAbsent: String?
        public let settleMs: Int?
        public let timeoutMs: Int

        public init(
            urlContains: String? = nil,
            titleContains: String? = nil,
            selectorExists: String? = nil,
            selectorAbsent: String? = nil,
            selectorCountSelector: String? = nil,
            selectorCountExact: Int? = nil,
            selectorCountMin: Int? = nil,
            selectorCountMax: Int? = nil,
            textContains: String? = nil,
            textAbsent: String? = nil,
            settleMs: Int? = nil,
            timeoutMs: Int = 0
        ) {
            self.urlContains = urlContains
            self.titleContains = titleContains
            self.selectorExists = selectorExists
            self.selectorAbsent = selectorAbsent
            self.selectorCountSelector = selectorCountSelector
            self.selectorCountExact = selectorCountExact
            self.selectorCountMin = selectorCountMin
            self.selectorCountMax = selectorCountMax
            self.textContains = textContains
            self.textAbsent = textAbsent
            self.settleMs = settleMs.map { max(50, min(10_000, $0)) }
            let defaultTimeout = self.settleMs.map { min(15_000, max(2_000, $0 * 4)) } ?? 0
            self.timeoutMs = max(0, min(15_000, timeoutMs > 0 ? timeoutMs : defaultTimeout))
        }

        public static func parse(_ raw: Any?) throws -> ChromeExpectSpec? {
            guard let raw else { return nil }
            guard let dict = raw as? [String: Any] else {
                throw CUError(.invalidParams, "cu_chrome 'expect' must be an object.")
            }
            func nonEmptyStr(_ key: String) -> String? {
                guard let s = dict[key] as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            func optInt(_ key: String) throws -> Int? {
                guard let v = dict[key] else { return nil }
                if v is NSNull { return nil }
                if let n = v as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() {
                        throw CUError(.invalidParams, "expect.\(key) must be an integer.")
                    }
                    let d = n.doubleValue
                    guard d.isFinite && floor(d) == d else {
                        throw CUError(.invalidParams, "expect.\(key) must be an integer.")
                    }
                    return n.intValue
                }
                throw CUError(.invalidParams, "expect.\(key) must be an integer.")
            }

            let urlContains = nonEmptyStr("url_contains")
            let titleContains = nonEmptyStr("title_contains")
            let selectorExists = nonEmptyStr("selector_exists")
            let selectorAbsent = nonEmptyStr("selector_absent")
            let textContains = nonEmptyStr("text_contains")
            let textAbsent = nonEmptyStr("text_absent")
            var countSel: String?
            var countExact: Int?
            var countMin: Int?
            var countMax: Int?
            if let scRaw = dict["selector_count"] {
                guard let sc = scRaw as? [String: Any] else {
                    throw CUError(.invalidParams, "expect.selector_count must be an object {selector, exact?, min?, max?}.")
                }
                if let s = sc["selector"] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { countSel = t }
                }
                if countSel == nil {
                    throw CUError(.invalidParams, "expect.selector_count requires a non-empty 'selector'.")
                }
                if let n = sc["exact"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countExact = n.intValue }
                if let n = sc["min"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countMin = n.intValue }
                if let n = sc["max"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countMax = n.intValue }
                if countExact == nil && countMin == nil && countMax == nil {
                    throw CUError(.invalidParams, "expect.selector_count requires at least one of 'exact', 'min', or 'max'.")
                }
            }
            let settleMs = try optInt("settle_ms")
            if let s = settleMs, s < 50 {
                throw CUError(.invalidParams, "expect.settle_ms must be >= 50 (got \(s)).")
            }
            let timeoutMs = try optInt("timeout_ms") ?? 0
            let hasAny = (urlContains != nil || titleContains != nil || selectorExists != nil ||
                          selectorAbsent != nil || countSel != nil || textContains != nil || textAbsent != nil ||
                          settleMs != nil)
            guard hasAny else {
                throw CUError(.invalidParams, "cu_chrome 'expect' must specify at least one predicate (url_contains, title_contains, selector_exists, selector_absent, selector_count, text_contains, text_absent, settle_ms).")
            }
            return ChromeExpectSpec(
                urlContains: urlContains,
                titleContains: titleContains,
                selectorExists: selectorExists,
                selectorAbsent: selectorAbsent,
                selectorCountSelector: countSel,
                selectorCountExact: countExact,
                selectorCountMin: countMin,
                selectorCountMax: countMax,
                textContains: textContains,
                textAbsent: textAbsent,
                settleMs: settleMs,
                timeoutMs: timeoutMs
            )
        }
    }

    /// Deterministic in-page FNV-1a 64-bit structural DOM fingerprint (two 32-bit halves -> 16-char hex).
    /// Walks document + open Shadow DOM + same-origin iframes and NEVER hashes secret/password values.
    public static let domHashHelperJS: String = """
    const __agyDomHash = () => {
      let h1 = 0x811c9dc5 >>> 0;
      let h2 = 0x811c9dc5 ^ 0x9e3779b9;
      const mix = (str) => {
        const s = String(str || '');
        for (let i = 0; i < s.length; i++) {
          const c = s.charCodeAt(i);
          h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
          h2 = Math.imul(h2 ^ (c + i), 0x01000193) >>> 0;
        }
        h1 = Math.imul(h1 ^ 0x7c, 0x01000193) >>> 0;
        h2 = Math.imul(h2 ^ 0x7c, 0x01000193) >>> 0;
      };
      const secretRe = /pass(word|code|phrase)?|secret|token|otp|2fa|mfa|cvv|cvc|ssn|pin|auth[-_]?code|cc[-_ ]?(number|csc|cvv|cvc|exp|name)|card[-_ ]?(number|num)|iban|routing|account[-_ ]?num|credit[-_ ]?card|security[-_ ]?code/i;
      const sel = 'a, button, input, textarea, select, [role="button"], [role="link"], [role="textbox"], [contenteditable="true"], [tabindex]:not([tabindex="-1"]), [onclick]';
      mix((typeof location !== 'undefined' && location.href) || '');
      mix((typeof document !== 'undefined' && document.title) || '');
      const nodes = [];
      const walk = (root) => {
        if (!root || nodes.length >= 300) return;
        if (root.nodeType === 1) {
          let match = !!(root.matches && root.matches(sel));
          if (!match && typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
            try {
              const cs = window.getComputedStyle(root);
              const tag = (root.tagName || '').toLowerCase();
              if (cs && cs.cursor === 'pointer' && tag !== 'html' && tag !== 'body' && tag !== 'main' && tag !== 'section' && tag !== 'article' && tag !== 'svg' && tag !== 'path') {
                match = true;
              }
            } catch (_) {}
          }
          if (match) nodes.push(root);
        }
        if (root.shadowRoot) walk(root.shadowRoot);
        if (root.tagName === 'IFRAME') {
          try { if (root.contentDocument && root.contentDocument.body) walk(root.contentDocument.body); } catch (_) {}
        }
        const kids = root.children || [];
        for (let i = 0; i < kids.length && nodes.length < 300; i++) walk(kids[i]);
      };
      if (typeof document !== 'undefined') walk(document.body || document.documentElement);
      for (let i = 0; i < nodes.length; i++) {
        const el = nodes[i];
        const tag = (el.tagName || '').toLowerCase();
        const type = (el.getAttribute && el.getAttribute('type') || '').toLowerCase();
        const role = (el.getAttribute && el.getAttribute('role') || '').toLowerCase();
        const id = el.id || '';
        const name = (el.getAttribute && el.getAttribute('name') || '');
        const aria = (el.getAttribute && el.getAttribute('aria-label') || '');
        const meta = type + ' ' + name + ' ' + id + ' ' + aria;
        const isSecret = (tag === 'input' && type === 'password') || secretRe.test(meta);
        const label = isSecret ? (aria || name || id) : ((aria || el.innerText || el.textContent || name || id || '').replace(/\\s+/g, ' ').trim().slice(0, 80));
        mix(tag + ':' + role + ':' + id + ':' + name + ':' + (el.disabled ? '1' : '0') + ':' + label);
      }
      return (h1 >>> 0).toString(16).padStart(8, '0') + (h2 >>> 0).toString(16).padStart(8, '0');
    };
    """

    /// Swift-side deterministic structural DOM fingerprint helper for unit tests and offline checks.
    public static func computeDOMHash(url: String, title: String, elements: [[String: Any]]) -> String {
        var lines: [String] = [url, title]
        lines.reserveCapacity(elements.count + 2)
        for el in elements.prefix(300) {
            let tag = (el["tag"] as? String ?? "").lowercased()
            let role = (el["role"] as? String ?? "").lowercased()
            let id = el["id"] as? String ?? ""
            let name = el["name"] as? String ?? ""
            let disabled = ((el["disabled"] as? Bool) ?? false) ? "1" : "0"
            let label = (el["redacted"] as? Bool == true) ? "" : (el["label"] as? String ?? "")
            lines.append("\(tag):\(role):\(id):\(name):\(disabled):\(label)")
        }
        let data = Data(lines.joined(separator: "\n").utf8)
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func domSnapshotScript(maxElements: Int = 120) -> String {
        let clampedMax = min(max(10, maxElements), 300)
        return """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ error: 'BLOCKED_SCHEME', url: location.href || '' });
          }
          \(ChromeBridge.domHashHelperJS)
          const maxEl = \(clampedMax);
          const secretRe = /pass(word|code|phrase)?|secret|token|otp|2fa|mfa|cvv|cvc|ssn|pin|auth[-_]?code|cc[-_ ]?(number|csc|cvv|cvc|exp|name)|card[-_ ]?(number|num)|iban|routing|account[-_ ]?num|credit[-_ ]?card|security[-_ ]?code/i;
          const sel = 'a, button, input, textarea, select, [role="button"], [role="link"], [role="textbox"], [contenteditable="true"], [tabindex]:not([tabindex="-1"]), [onclick]';
          let shadowRootsVisited = 0;
          function isMatchedInteractive(el, style) {
            if (!el || el.nodeType !== 1) return false;
            if (el.matches && el.matches(sel)) return true;
            if (style && style.cursor === 'pointer') {
              const tag = (el.tagName || '').toLowerCase();
              if (tag !== 'html' && tag !== 'body' && tag !== 'main' && tag !== 'section' && tag !== 'article') {
                return true;
              }
            }
            return false;
          }
          const nodes = [];
          const nodeShadowHosts = [];
          function collectMatching(root, maxScan) {
            const seen = new Set();
            const walk = (n, hasInteractiveAncestor, curShadowHost) => {
              if (!n || nodes.length >= maxScan) return;
              let matchedSelf = false;
              if (n.nodeType === 1) {
                const directMatch = !!(n.matches && n.matches(sel));
                let cursorMatch = false;
                if (!directMatch && !hasInteractiveAncestor && typeof window.getComputedStyle === 'function') {
                  const tag = (n.tagName || '').toLowerCase();
                  if (tag !== 'html' && tag !== 'body' && tag !== 'svg' && tag !== 'path') {
                    try {
                      const cs = window.getComputedStyle(n);
                      cursorMatch = (cs && cs.cursor === 'pointer' && isMatchedInteractive(n, cs));
                    } catch (_) {}
                  }
                }
                if (directMatch || cursorMatch) {
                  if (!seen.has(n)) {
                    seen.add(n);
                    nodes.push(n);
                    nodeShadowHosts.push(curShadowHost);
                  }
                  matchedSelf = true;
                }
              }
              if (n.shadowRoot) { shadowRootsVisited++; walk(n.shadowRoot, false, n); }
              if (n.tagName === 'IFRAME') {
                try { if (n.contentDocument && n.contentDocument.body) walk(n.contentDocument.body, false, null); } catch (_) {}
              }
              const kids = n.children || [];
              const nextAnc = hasInteractiveAncestor || matchedSelf;
              for (let i = 0; i < kids.length && nodes.length < maxScan; i++) walk(kids[i], nextAnc, curShadowHost);
            };
            walk(root, false, null);
          }
          function isOccludedByPaintOrder(el, rect, shadowHost) {
            if (el.ownerDocument && el.ownerDocument !== document) return false;
            const rootNode = (typeof el.getRootNode === 'function') ? el.getRootNode() : (shadowHost && shadowHost.shadowRoot ? shadowHost.shadowRoot : document);
            const queryRoot = (rootNode && typeof rootNode.elementsFromPoint === 'function')
              ? rootNode
              : ((shadowHost || (rootNode && rootNode.host)) ? null : document);
            if (!queryRoot || typeof queryRoot.elementsFromPoint !== 'function') return false;
            const vw = window.innerWidth || 0;
            const vh = window.innerHeight || 0;
            if (vw <= 0 || vh <= 0) return false;
            if (rect.right <= 0 || rect.bottom <= 0 || rect.left >= vw || rect.top >= vh) return false;
            const cx = Math.min(vw - 1, Math.max(0, Math.round(rect.left + rect.width / 2)));
            const cy = Math.min(vh - 1, Math.max(0, Math.round(rect.top + rect.height / 2)));
            const hits = queryRoot.elementsFromPoint(cx, cy);
            if (!hits || !hits.length) return false;
            const top = hits[0];
            if (!top || top === el) return false;
            if (typeof el.contains === 'function' && el.contains(top)) return false;
            if (shadowHost && top === shadowHost) return false;
            if (rootNode && rootNode.host && top === rootNode.host) return false;
            if (top.tagName === 'LABEL') {
              if (typeof top.contains === 'function' && top.contains(el)) return false;
              if (el.id && top.htmlFor === el.id) return false;
            }
            return true;
          }
          collectMatching(document.body || document.documentElement, 2500);
          const items = [];
          const refNodes = [];
          let redactedCount = 0;
          let occludedCount = 0;
          for (let i = 0; i < nodes.length && items.length < maxEl; i++) {
            const el = nodes[i];
            const tag = (el.tagName || '').toLowerCase();
            const type = (el.getAttribute('type') || '').toLowerCase();
            const rect = el.getBoundingClientRect();
            const isHiddenFile = (tag === 'input' && type === 'file');
            if (!isHiddenFile && (rect.width < 2 || rect.height < 2)) continue;
            const style = window.getComputedStyle(el);
            if (!isHiddenFile && (style.visibility === 'hidden' || style.display === 'none' || style.opacity === '0')) continue;
            if (!isHiddenFile && style.pointerEvents === 'none') continue;
            if (!isHiddenFile && el.closest && el.closest('[inert]')) continue;
            if (!isHiddenFile && isOccludedByPaintOrder(el, rect, nodeShadowHosts[i])) {
              occludedCount++;
              continue;
            }
            const role = el.getAttribute('role') || '';
            const aria = el.getAttribute('aria-label') || '';
            const name = el.getAttribute('name') || '';
            const id = el.id || '';
            let assocLabel = '';
            if (id) {
              const doc = el.ownerDocument || document;
              const lbl = doc.querySelector ? doc.querySelector('label[for="' + id.replace(/"/g, '\\\\"') + '"]') : null;
              if (lbl) assocLabel = (lbl.innerText || lbl.textContent || '').trim();
            }
            const placeholder = el.getAttribute('placeholder') || '';
            const autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            const meta = [type, name, id, aria, assocLabel, placeholder, autocomplete].join(' ');
            const isSecret = (tag === 'input' && type === 'password')
              || autocomplete === 'one-time-code'
              || autocomplete.includes('password')
              || autocomplete.startsWith('cc-')
              || secretRe.test(meta);
            let value = '';
            if (isSecret) {
              value = '<REDACTED>';
              redactedCount++;
            } else if ('value' in el && el.value !== undefined && el.value !== null) {
              value = String(el.value).slice(0, 120);
            }
            const rawLabel = isSecret
              ? (aria || assocLabel || placeholder || name || id || '')
              : (aria || assocLabel || el.innerText || el.textContent || placeholder || name || id || '');
            const label = rawLabel.replace(/\\s+/g, ' ').trim().slice(0, 120);
            const idx = items.length;
            items.push({
              index: idx,
              tag,
              type: type || undefined,
              role: role || undefined,
              label,
              value: value || undefined,
              redacted: isSecret || undefined,
              href: tag === 'a' ? (el.getAttribute('href') || '').slice(0, 180) : undefined,
              rect: [Math.round(rect.left), Math.round(rect.top), Math.round(rect.width), Math.round(rect.height)],
              disabled: !!el.disabled
            });
            refNodes.push(el);
          }
          const domHash = __agyDomHash();
          if (typeof window !== 'undefined') {
            window.__agyDomRefs = { dom_hash: domHash, items: refNodes };
          }
          const scroller = document.scrollingElement || document.documentElement || document.body;
          const scrollTop = Math.max(0, Math.round(window.scrollY || (scroller && scroller.scrollTop) || 0));
          const scrollHeight = Math.max(0, Math.round((scroller && scroller.scrollHeight) || 0));
          const vh = Math.max(0, Math.round(window.innerHeight || 0));
          const pixelsAbove = scrollTop;
          const pixelsBelow = Math.max(0, scrollHeight - scrollTop - vh);
          return JSON.stringify({
            title: document.title || '',
            url: location.href || '',
            dom_hash: domHash,
            viewport: [window.innerWidth, window.innerHeight],
            scroll: {
              top: scrollTop,
              height: scrollHeight,
              viewport_height: vh,
              pixels_above: pixelsAbove,
              pixels_below: pixelsBelow
            },
            element_count: items.length,
            occluded_count: occludedCount,
            redacted_count: redactedCount,
            shadow_roots_visited: shadowRootsVisited,
            elements: items
          });
        })()
        """
    }

    public static func filterDomSnapshotElements(_ elements: [[String: Any]], query: String) -> [[String: Any]] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return elements }
        let textKeys = ["label", "text", "aria_label", "placeholder", "role", "tag", "name", "id", "href", "type"]
        return elements.filter { el in
            for key in textKeys {
                if let val = el[key] as? String, !val.isEmpty, val.lowercased().contains(needle) {
                    return true
                }
            }
            let isRedacted = (el["is_secret"] as? Bool) == true || (el["redacted"] as? Bool) == true
            if !isRedacted,
               let val = el["value"] as? String,
               !val.isEmpty,
               val != "<REDACTED>",
               val.lowercased().contains(needle) {
                return true
            }
            return false
        }
    }

    public func domSnapshot(
        maxElements: Int = 120,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        compact: Bool = false,
        delta: Bool = false,
        query: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.domSnapshotScript(maxElements: maxElements)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            var fallback: [String: Any] = [
                "ok": true,
                "action": "dom_snapshot",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
            if let tid = execResult.tabId { fallback["tab_id"] = tid }
            if let wid = execResult.chromeWindowId { fallback["chrome_window_id"] = wid }
            return fallback
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside Chrome DOM snapshot.")
        }
        parsed["ok"] = true
        parsed["action"] = "dom_snapshot"
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        if let elems = parsed["elements"] as? [[String: Any]] {
            let tabKey = execResult.tabId.map { "tab:\($0)" } ?? "url:\(execResult.url)"
            let domHash = (parsed["dom_hash"] as? String) ?? ""
            let annotated = annotateNewElementsWithDelta(tabKey: tabKey, url: execResult.url, domHash: domHash, elements: elems)
            parsed["new_element_count"] = annotated.newCount
            var outputElems = annotated.elements
            if delta {
                parsed["delta_mode"] = true
                parsed["unchanged"] = annotated.unchanged
                parsed["removed_count"] = annotated.removedCount
                if annotated.unchanged {
                    outputElems = []
                } else {
                    outputElems = annotated.elements.filter { ($0["is_new"] as? Bool) == true }
                }
            }
            if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                parsed["query"] = q
                parsed["scanned_count"] = outputElems.count
                outputElems = ChromeBridge.filterDomSnapshotElements(outputElems, query: q)
                parsed["matched_count"] = outputElems.count
                parsed["element_count"] = outputElems.count
            }
            if compact {
                parsed.removeValue(forKey: "elements")
                parsed["dom_lines"] = outputElems.map { ChromeBridge.formatCompactDOMLine($0) }
                parsed["compact"] = true
            } else {
                parsed["elements"] = outputElems
            }
        }
        return parsed
    }

    // MARK: - Indexed DOM Actions (browser-use style WeakRef/index registry)

    private static let domIndexSecretCheckJS: String = """
      const secretRe = /pass(word|code|phrase)?|secret|token|otp|2fa|mfa|cvv|cvc|ssn|pin|auth[-_]?code|cc[-_ ]?(number|csc|cvv|cvc|exp|name)|card[-_ ]?(number|num)|iban|routing|account[-_ ]?num|credit[-_ ]?card|security[-_ ]?code/i;
      function __agyIsSecretEl(el) {
        const tag = (el.tagName || '').toLowerCase();
        const type = (el.getAttribute && (el.getAttribute('type') || '')).toLowerCase();
        const autocomplete = (el.getAttribute && (el.getAttribute('autocomplete') || '')).toLowerCase();
        const aria = (el.getAttribute && el.getAttribute('aria-label')) || '';
        const name = (el.getAttribute && el.getAttribute('name')) || '';
        const id = el.id || '';
        const placeholder = (el.getAttribute && el.getAttribute('placeholder')) || '';
        let assocLabel = '';
        if (id && document.querySelector) {
          const escId = id.replace(/\\\\/g, '\\\\\\\\').replace(/"/g, '\\\\"');
          const lbl = document.querySelector('label[for="' + escId + '"]');
          if (lbl) assocLabel = (lbl.innerText || lbl.textContent || '').trim();
        }
        const meta = [type, name, id, aria, assocLabel, placeholder, autocomplete].join(' ');
        const isSecret = (tag === 'input' && type === 'password')
          || autocomplete === 'one-time-code'
          || autocomplete.includes('password')
          || autocomplete.startsWith('cc-')
          || secretRe.test(meta);
        const rawLabel = isSecret
          ? (aria || assocLabel || placeholder || name || id || '')
          : (aria || assocLabel || el.innerText || el.textContent || placeholder || name || id || '');
        return {
          tag,
          type,
          role: (el.getAttribute && el.getAttribute('role')) || '',
          label: rawLabel.replace(/\\s+/g, ' ').trim().slice(0, 120),
          is_secret: isSecret
        };
      }
    """

    public static func inspectDomIndexScript(index: Int, expectedDomHash: String? = nil) -> String {
        let exp = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return """
        (() => {
          \(ChromeBridge.domHashHelperJS)
          \(ChromeBridge.domIndexSecretCheckJS)
          const refs = (typeof window !== 'undefined') ? window.__agyDomRefs : null;
          if (!refs || !Array.isArray(refs.items)) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', message: 'No dom_snapshot refs cached on this page; run dom_snapshot first.' });
          }
          const actualHash = __agyDomHash();
          const expectedHash = \(ChromeBridge.jsStringLiteral(exp)) || refs.dom_hash || '';
          if (expectedHash && actualHash !== expectedHash) {
            return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedHash, actual_dom_hash: actualHash });
          }
          const idx = \(index);
          const el = refs.items[idx];
          if (!el || el.isConnected === false) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', index: idx, count: refs.items.length });
          }
          const info = __agyIsSecretEl(el);
          return JSON.stringify({
            ok: true,
            index: idx,
            tag: info.tag,
            type: info.type,
            role: info.role,
            label: info.label,
            is_secret: info.is_secret,
            dom_hash: actualHash
          });
        })()
        """
    }

    public static func clickIndexScript(index: Int, expectedDomHash: String? = nil, allowDestructive: Bool = false) -> String {
        let exp = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return """
        (() => {
          \(ChromeBridge.domHashHelperJS)
          \(ChromeBridge.domIndexSecretCheckJS)
          const refs = (typeof window !== 'undefined') ? window.__agyDomRefs : null;
          if (!refs || !Array.isArray(refs.items)) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', message: 'No dom_snapshot refs cached on this page; run dom_snapshot first.' });
          }
          const beforeHash = __agyDomHash();
          const expectedHash = \(ChromeBridge.jsStringLiteral(exp)) || refs.dom_hash || '';
          if (expectedHash && beforeHash !== expectedHash) {
            return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedHash, actual_dom_hash: beforeHash });
          }
          const idx = \(index);
          const el = refs.items[idx];
          if (!el || el.isConnected === false) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', index: idx, count: refs.items.length });
          }
          const info = __agyIsSecretEl(el);
          if (el.disabled || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) {
            return JSON.stringify({ ok: false, error: 'ELEMENT_DISABLED', index: idx, label: info.label });
          }
          const allowDestructive = \(allowDestructive ? "true" : "false");
          if (!allowDestructive) {
            const normLabel = String(info.label || '').replace(/[\\u2018\\u2019]/g, "'");
            const destructiveSuperset = /\\b(?:delete|remove|destroy|erase|wipe|drop|purge|reset|revoke|terminate|cancel|close\\s+(?:(?:my|your|the)\\s+)?account|uninstall|format|shutdown|shut\\s+down|restart|reboot|log\\s*out|sign\\s*out|submit|send|post|repost|publish|reply|tweet|comment|confirm|approve|authorize|grant|sign|block|pay|payout|refund|charge|purchase|buy|order|checkout|transfer|wire|withdraw|disburse|reimburse|debit|settle|remit|book|apply|deploy|merge|push|force|overwrite|replace|discard|empty\\s+trash|move\\s+to\\s+trash|trash|don'?t\\s+save|deactivate|unsubscribe|unfriend|go\\s+live|ok|okay|yes|continue|next|done|accept|agree|allow|always\\s+allow|proceed)\\b/i;
            if (destructiveSuperset.test(normLabel)) {
              let dialogCtx = '';
              try {
                const dlg = (typeof el.closest === 'function')
                  ? (el.closest('[role="dialog"],[role="alertdialog"],dialog,.modal,[aria-modal="true"]')
                     || el.closest('form,article,section,[role="region"],[role="listitem"],[class*="card"],[class*="panel"],[class*="row"],tr,li')
                     || el.parentElement)
                  : el.parentElement;
                if (dlg && dlg.innerText) {
                  dialogCtx = String(dlg.innerText).replace(/\\s+/g, ' ').trim().slice(0, 400);
                }
              } catch (_) {}
              return JSON.stringify({
                ok: false,
                error: 'DESTRUCTIVE_CONFIRM_CHECK',
                index: idx,
                tag: info.tag,
                label: info.label,
                dialog_context: dialogCtx,
                dom_hash: beforeHash
              });
            }
          }
          if (typeof el.scrollIntoView === 'function') {
            el.scrollIntoView({ block: 'center', inline: 'nearest' });
          }
          if (typeof el.focus === 'function') el.focus();
          if (typeof el.click === 'function') el.click();
          const afterHash = __agyDomHash();
          return JSON.stringify({
            ok: true,
            action: 'click_index',
            index: idx,
            tag: info.tag,
            label: info.label,
            dom_hash_before: beforeHash,
            dom_hash_after: afterHash,
            changed: afterHash !== beforeHash
          });
        })()
        """
    }

    public static func fillFieldsScript(
        fields: [(index: Int, text: String, clearFirst: Bool)],
        expectedDomHash: String? = nil
    ) -> String {
        let exp = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let specJSON = fields.map { f in
            "{\"index\":\(f.index),\"text\":\(ChromeBridge.jsStringLiteral(f.text)),\"clear_first\":\(f.clearFirst ? "true" : "false")}"
        }.joined(separator: ",")
        return """
        (() => {
          \(ChromeBridge.domHashHelperJS)
          \(ChromeBridge.domIndexSecretCheckJS)
          const refs = (typeof window !== 'undefined') ? window.__agyDomRefs : null;
          if (!refs || !Array.isArray(refs.items)) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', message: 'No dom_snapshot refs cached on this page; run dom_snapshot first.' });
          }
          const beforeHash = __agyDomHash();
          const expectedHash = \(ChromeBridge.jsStringLiteral(exp)) || refs.dom_hash || '';
          if (expectedHash && beforeHash !== expectedHash) {
            return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedHash, actual_dom_hash: beforeHash });
          }
          const specs = [\(specJSON)];
          // Phase 1: Validate every field before mutating any element (atomic batch).
          const resolved = [];
          for (const spec of specs) {
            const idx = spec.index;
            const el = refs.items[idx];
            if (!el || el.isConnected === false) {
              return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', index: idx, count: refs.items.length });
            }
            const info = __agyIsSecretEl(el);
            if (info.is_secret) {
              return JSON.stringify({ ok: false, error: 'SECRET_FIELD_BLOCKED', index: idx, label: info.label });
            }
            if (el.disabled || el.readOnly || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) {
              return JSON.stringify({ ok: false, error: 'ELEMENT_DISABLED', index: idx, label: info.label });
            }
            resolved.push({ spec, el, info });
          }
          // Phase 2: Apply all mutations using native value setters for React/SPA compatibility.
          const results = [];
          for (const item of resolved) {
            const { spec, el, info } = item;
            if (typeof el.scrollIntoView === 'function') {
              el.scrollIntoView({ block: 'center', inline: 'nearest' });
            }
            if (typeof el.focus === 'function') el.focus();
            const incoming = spec.text;
            const clearFirst = spec.clear_first !== false;
            if (info.tag === 'input' || info.tag === 'textarea') {
              const nextVal = clearFirst ? incoming : String(el.value || '') + incoming;
              const proto = (info.tag === 'textarea' && typeof HTMLTextAreaElement !== 'undefined')
                ? HTMLTextAreaElement.prototype
                : (typeof HTMLInputElement !== 'undefined' ? HTMLInputElement.prototype : null);
              const desc = proto ? Object.getOwnPropertyDescriptor(proto, 'value') : null;
              if (desc && typeof desc.set === 'function') {
                desc.set.call(el, nextVal);
              } else {
                el.value = nextVal;
              }
            } else {
              el.textContent = clearFirst ? incoming : String(el.textContent || '') + incoming;
            }
            if (typeof el.dispatchEvent === 'function' && typeof Event === 'function') {
              el.dispatchEvent(new Event('input', { bubbles: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
            }
            results.push({ index: spec.index, tag: info.tag, label: info.label, length: incoming.length });
          }
          const afterHash = __agyDomHash();
          return JSON.stringify({
            ok: true,
            action: 'fill_fields',
            filled_count: results.length,
            results,
            dom_hash_before: beforeHash,
            dom_hash_after: afterHash,
            changed: afterHash !== beforeHash
          });
        })()
        """
    }

    public static func typeIndexScript(index: Int, text: String, clearFirst: Bool = true, expectedDomHash: String? = nil) -> String {
        let exp = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return """
        (() => {
          \(ChromeBridge.domHashHelperJS)
          \(ChromeBridge.domIndexSecretCheckJS)
          const refs = (typeof window !== 'undefined') ? window.__agyDomRefs : null;
          if (!refs || !Array.isArray(refs.items)) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', message: 'No dom_snapshot refs cached on this page; run dom_snapshot first.' });
          }
          const beforeHash = __agyDomHash();
          const expectedHash = \(ChromeBridge.jsStringLiteral(exp)) || refs.dom_hash || '';
          if (expectedHash && beforeHash !== expectedHash) {
            return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedHash, actual_dom_hash: beforeHash });
          }
          const idx = \(index);
          const el = refs.items[idx];
          if (!el || el.isConnected === false) {
            return JSON.stringify({ ok: false, error: 'INDEX_OUT_OF_RANGE', index: idx, count: refs.items.length });
          }
          const info = __agyIsSecretEl(el);
          if (info.is_secret) {
            return JSON.stringify({ ok: false, error: 'SECRET_FIELD_BLOCKED', index: idx, label: info.label });
          }
          if (el.disabled || el.readOnly || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) {
            return JSON.stringify({ ok: false, error: 'ELEMENT_DISABLED', index: idx, label: info.label });
          }
          if (typeof el.scrollIntoView === 'function') {
            el.scrollIntoView({ block: 'center', inline: 'nearest' });
          }
          if (typeof el.focus === 'function') el.focus();
          const incoming = \(ChromeBridge.jsStringLiteral(text));
          const clearFirst = \(clearFirst ? "true" : "false");
          if (info.tag === 'input' || info.tag === 'textarea') {
            const nextVal = clearFirst ? incoming : String(el.value || '') + incoming;
            const proto = (info.tag === 'textarea' && typeof HTMLTextAreaElement !== 'undefined')
              ? HTMLTextAreaElement.prototype
              : (typeof HTMLInputElement !== 'undefined' ? HTMLInputElement.prototype : null);
            const desc = proto ? Object.getOwnPropertyDescriptor(proto, 'value') : null;
            if (desc && typeof desc.set === 'function') {
              desc.set.call(el, nextVal);
            } else {
              el.value = nextVal;
            }
          } else {
            el.textContent = clearFirst ? incoming : String(el.textContent || '') + incoming;
          }
          if (typeof el.dispatchEvent === 'function' && typeof Event === 'function') {
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          const afterHash = __agyDomHash();
          return JSON.stringify({
            ok: true,
            action: 'type_index',
            index: idx,
            tag: info.tag,
            label: info.label,
            length: incoming.length,
            dom_hash_before: beforeHash,
            dom_hash_after: afterHash,
            changed: afterHash !== beforeHash
          });
        })()
        """
    }

    public struct DomIndexInfo: Sendable {
        public let index: Int
        public let tag: String
        public let type: String
        public let role: String
        public let label: String
        public let isSecret: Bool
        public let domHash: String
    }

    public func inspectDomIndex(
        index: Int,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> DomIndexInfo {
        guard index >= 0 else {
            throw CUError(.invalidParams, "DOM element index must be >= 0 (got \(index)).")
        }
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.inspectDomIndexScript(index: index, expectedDomHash: expectedDomHash)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              let parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse inspectDomIndex result.")
        }
        if (parsed["ok"] as? Bool) != true {
            let err = (parsed["error"] as? String) ?? ""
            if err == "DOM_HASH_MISMATCH" {
                throw CUError(.stateMismatch, "Chrome DOM changed before indexed action (expected '\(parsed["expected_dom_hash"] ?? "")', actual '\(parsed["actual_dom_hash"] ?? "")'). Run dom_snapshot again.")
            }
            throw CUError(.staleRef, (parsed["message"] as? String) ?? "DOM index \(index) is out of range or stale; run dom_snapshot first.")
        }
        return DomIndexInfo(
            index: (parsed["index"] as? NSNumber)?.intValue ?? index,
            tag: (parsed["tag"] as? String) ?? "",
            type: (parsed["type"] as? String) ?? "",
            role: (parsed["role"] as? String) ?? "",
            label: (parsed["label"] as? String) ?? "",
            isSecret: (parsed["is_secret"] as? Bool) ?? false,
            domHash: (parsed["dom_hash"] as? String) ?? ""
        )
    }

    public struct ClickConfirmChallenge: Sendable {
        public let index: Int
        public let tag: String
        public let label: String
        public let dialogContext: String?
        public let domHash: String
    }

    public enum ClickIndexOutcome {
        case clicked([String: Any])
        case needsConfirmCheck(ClickConfirmChallenge)
    }

    public func clickIndexSinglePass(
        index: Int,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil,
        allowDestructive: Bool = false
    ) throws -> ClickIndexOutcome {
        guard index >= 0 else {
            throw CUError(.invalidParams, "DOM element index must be >= 0 (got \(index)).")
        }
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.clickIndexScript(index: index, expectedDomHash: expectedDomHash, allowDestructive: allowDestructive)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse click_index result.")
        }
        if (parsed["ok"] as? Bool) != true {
            let err = (parsed["error"] as? String) ?? ""
            if err == "DESTRUCTIVE_CONFIRM_CHECK" {
                let rawCtx = (parsed["dialog_context"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .needsConfirmCheck(ClickConfirmChallenge(
                    index: (parsed["index"] as? NSNumber)?.intValue ?? index,
                    tag: (parsed["tag"] as? String) ?? "",
                    label: (parsed["label"] as? String) ?? "",
                    dialogContext: rawCtx.isEmpty ? nil : rawCtx,
                    domHash: (parsed["dom_hash"] as? String) ?? ""
                ))
            }
            if err == "DOM_HASH_MISMATCH" {
                throw CUError(.stateMismatch, "Chrome DOM changed before click_index (expected '\(parsed["expected_dom_hash"] ?? "")', actual '\(parsed["actual_dom_hash"] ?? "")').")
            }
            if err == "ELEMENT_DISABLED" {
                throw CUError(.actionFailed, "Element at index \(index) is disabled or read-only.")
            }
            throw CUError(.staleRef, (parsed["message"] as? String) ?? "DOM index \(index) is out of range or stale; run dom_snapshot first.")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return .clicked(parsed)
    }

    public func clickIndex(
        index: Int,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil,
        allowDestructive: Bool = false
    ) throws -> [String: Any] {
        switch try clickIndexSinglePass(
            index: index,
            windowIndex: windowIndex,
            tabIndex: tabIndex,
            tabId: tabId,
            expectedUrlContains: expectedUrlContains,
            expectedDomHash: expectedDomHash,
            allowDestructive: allowDestructive
        ) {
        case .clicked(let out):
            return out
        case .needsConfirmCheck(let ch):
            throw CUError(.confirmRequired, "Target '\(ch.label)' requires destructive-action confirmation.", details: [
                "index": ch.index,
                "label": ch.label,
                "dom_hash": ch.domHash
            ])
        }
    }

    public func fillFields(
        fields: [(index: Int, text: String, clearFirst: Bool)],
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        guard !fields.isEmpty else {
            throw CUError(.invalidParams, "cu_chrome(action:'fill_fields') requires non-empty fields array.")
        }
        guard fields.count <= 50 else {
            throw CUError(.invalidParams, "cu_chrome(action:'fill_fields') allows at most 50 fields per batch (got \(fields.count)).")
        }
        for f in fields where f.index < 0 {
            throw CUError(.invalidParams, "DOM element index must be >= 0 (got \(f.index)).")
        }
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.fillFieldsScript(fields: fields, expectedDomHash: expectedDomHash)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse fill_fields result.")
        }
        if (parsed["ok"] as? Bool) != true {
            let err = (parsed["error"] as? String) ?? ""
            if err == "SECRET_FIELD_BLOCKED" {
                throw CUError(.secretFieldBlocked, "Blocked fill_fields into secret/credential field at index \(parsed["index"] ?? -1).")
            }
            if err == "DOM_HASH_MISMATCH" {
                throw CUError(.stateMismatch, "Chrome DOM changed before fill_fields (expected '\(parsed["expected_dom_hash"] ?? "")', actual '\(parsed["actual_dom_hash"] ?? "")').")
            }
            if err == "ELEMENT_DISABLED" {
                throw CUError(.actionFailed, "Element at index \(parsed["index"] ?? -1) is disabled or read-only.")
            }
            throw CUError(.staleRef, (parsed["message"] as? String) ?? "DOM index in fill_fields is out of range or stale; run dom_snapshot first.")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public func typeIndex(
        index: Int,
        text: String,
        clearFirst: Bool = true,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        guard index >= 0 else {
            throw CUError(.invalidParams, "DOM element index must be >= 0 (got \(index)).")
        }
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.typeIndexScript(index: index, text: text, clearFirst: clearFirst, expectedDomHash: expectedDomHash)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse type_index result.")
        }
        if (parsed["ok"] as? Bool) != true {
            let err = (parsed["error"] as? String) ?? ""
            if err == "SECRET_FIELD_BLOCKED" {
                throw CUError(.secretFieldBlocked, "Blocked type_index into secret/credential field at index \(index).")
            }
            if err == "DOM_HASH_MISMATCH" {
                throw CUError(.stateMismatch, "Chrome DOM changed before type_index (expected '\(parsed["expected_dom_hash"] ?? "")', actual '\(parsed["actual_dom_hash"] ?? "")').")
            }
            if err == "ELEMENT_DISABLED" {
                throw CUError(.actionFailed, "Element at index \(index) is disabled or read-only.")
            }
            throw CUError(.staleRef, (parsed["message"] as? String) ?? "DOM index \(index) is out of range or stale; run dom_snapshot first.")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    // MARK: - WebMCP Discovery & Calling (navigator.modelContext)

    public static func webmcpListScript() -> String {
        """
        (() => {
          const ctx = (typeof navigator !== 'undefined' && navigator.modelContext)
            ? navigator.modelContext
            : (typeof window !== 'undefined' ? window.__webmcp : null);
          if (!ctx) {
            return JSON.stringify({ ok: true, action: 'webmcp_list', supported: false, count: 0, tools: [] });
          }
          let rawTools = [];
          if (typeof ctx.getTools === 'function') {
            rawTools = ctx.getTools() || [];
          } else if (typeof ctx.listTools === 'function') {
            rawTools = ctx.listTools() || [];
          } else if (Array.isArray(ctx.tools)) {
            rawTools = ctx.tools;
          } else if (ctx.tools && typeof ctx.tools === 'object') {
            rawTools = Object.keys(ctx.tools).map(k => Object.assign({ name: k }, ctx.tools[k]));
          }
          const tools = Array.from(rawTools).map(t => ({
            name: String((t && t.name) || ''),
            description: String((t && t.description) || ''),
            inputSchema: (t && t.inputSchema) || null
          })).filter(t => t.name.length > 0);
          return JSON.stringify({ ok: true, action: 'webmcp_list', supported: true, count: tools.length, tools });
        })()
        """
    }

    public static func webmcpCallScript(toolName: String, toolArgsJSON: String, expectedDomHash: String? = nil) -> String {
        let exp = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return """
        (() => {
          \(ChromeBridge.domHashHelperJS)
          const expectedHash = \(ChromeBridge.jsStringLiteral(exp));
          if (expectedHash) {
            const actualHash = __agyDomHash();
            if (actualHash !== expectedHash) {
              return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedHash, actual_dom_hash: actualHash });
            }
          }
          const ctx = (typeof navigator !== 'undefined' && navigator.modelContext)
            ? navigator.modelContext
            : (typeof window !== 'undefined' ? window.__webmcp : null);
          if (!ctx) {
            return JSON.stringify({ ok: false, error: 'WEBMCP_UNSUPPORTED', message: 'Page does not expose navigator.modelContext.' });
          }
          const name = \(ChromeBridge.jsStringLiteral(toolName));
          let parsedArgs = {};
          try { parsedArgs = JSON.parse(\(ChromeBridge.jsStringLiteral(toolArgsJSON))); } catch (_) {}
          let res;
          if (typeof ctx.callTool === 'function') {
            res = ctx.callTool(name, parsedArgs);
          } else if (ctx.tools && ctx.tools[name] && typeof ctx.tools[name].execute === 'function') {
            res = ctx.tools[name].execute(parsedArgs);
          } else if (Array.isArray(ctx.tools)) {
            const found = ctx.tools.find(t => t && t.name === name);
            if (!found || typeof found.execute !== 'function') {
              return JSON.stringify({ ok: false, error: 'WEBMCP_TOOL_NOT_FOUND', tool_name: name });
            }
            res = found.execute(parsedArgs);
          } else {
            return JSON.stringify({ ok: false, error: 'WEBMCP_TOOL_NOT_FOUND', tool_name: name });
          }
          if (res && typeof res.then === 'function') {
            return JSON.stringify({ ok: false, error: 'ASYNC_TOOL_REQUIRES_CDP', tool_name: name });
          }
          return JSON.stringify({ ok: true, action: 'webmcp_call', tool_name: name, result: res === undefined ? null : res });
        })()
        """
    }

    public func webmcpList(
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let execResult = try executeAtomicJS(ChromeBridge.webmcpListScript(), windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse webmcp_list result.")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public func webmcpCall(
        toolName: String,
        toolArgs: [String: Any] = [:],
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        let trimmed = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CUError(.invalidParams, "cu_chrome(action:'webmcp_call') requires tool_name.")
        }
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let argsJSON = JSONCodec.stringify(toolArgs)
        let js = ChromeBridge.webmcpCallScript(toolName: trimmed, toolArgsJSON: argsJSON, expectedDomHash: expectedDomHash)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse webmcp_call result.")
        }
        if (parsed["ok"] as? Bool) != true {
            let err = (parsed["error"] as? String) ?? ""
            if err == "DOM_HASH_MISMATCH" {
                throw CUError(.stateMismatch, "Chrome DOM changed before webmcp_call.")
            }
            if err == "ASYNC_TOOL_REQUIRES_CDP" {
                throw CUError(.actionFailed, "WebMCP tool '\(trimmed)' returned a Promise; synchronous Apple Events cannot await promises. Connect CDP (--remote-debugging-port=9222) for async tools.")
            }
            throw CUError(.actionFailed, (parsed["message"] as? String) ?? "WebMCP tool '\(trimmed)' failed (\(err)).")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    // MARK: - Live Layout Audit (chrome-devtools-mcp inspired)

    public static func auditLayoutScript() -> String {
        """
        (() => {
          const docEl = document.documentElement || document.body;
          const vw = Math.round(window.innerWidth || 0);
          const vh = Math.round(window.innerHeight || 0);
          const sw = Math.round((docEl && docEl.scrollWidth) || 0);
          const overflowPx = Math.max(0, sw - vw);
          const brokenImages = [];
          const imgs = document.querySelectorAll ? document.querySelectorAll('img') : [];
          for (let i = 0; i < imgs.length && brokenImages.length < 20; i++) {
            const img = imgs[i];
            if (img && img.complete && img.naturalWidth === 0) {
              brokenImages.push({
                src: String(img.currentSrc || img.getAttribute('src') || '').slice(0, 180),
                alt: String(img.getAttribute('alt') || '').slice(0, 80)
              });
            }
          }
          let clippedTextCount = 0;
          const allEls = document.querySelectorAll ? document.querySelectorAll('p,span,a,button,h1,h2,h3,h4,li,label,td,th') : [];
          const scanLimit = Math.min(allEls.length, 600);
          for (let i = 0; i < scanLimit; i++) {
            const el = allEls[i];
            if (!el || !el.clientWidth || el.clientWidth < 10) continue;
            if (el.scrollWidth > el.clientWidth + 2) {
              const cs = window.getComputedStyle(el);
              if (cs && cs.overflowX === 'hidden') {
                clippedTextCount++;
              }
            }
          }
          return JSON.stringify({
            ok: true,
            action: 'audit_layout',
            viewport: [vw, vh],
            scroll_width: sw,
            horizontal_overflow_px: overflowPx,
            broken_image_count: brokenImages.length,
            broken_images: brokenImages,
            clipped_text_count: clippedTextCount
          });
        })()
        """
    }

    public func auditLayout(
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let execResult = try executeAtomicJS(ChromeBridge.auditLayoutScript(), windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Failed to parse audit_layout result.")
        }
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    /// Structured soft-block classification result for HTTP-200 pages that may actually be
    /// challenges, login walls, or empty SPA shells.
    public struct PageStatusClassification: Sendable {
        public let status: String
        public let signals: [String]
        public let recoveryHint: String?

        public init(status: String, signals: [String], recoveryHint: String?) {
            self.status = status
            self.signals = signals
            self.recoveryHint = recoveryHint
        }
    }

    /// Classify raw HTML for challenge interstitials, login walls, or empty SPA shells while
    /// ignoring inert/code containers (`<pre>`, `<code>`, `<template>`, `<noscript>`, `<textarea>`, `<style>`)
    /// so technical docs mentioning Cloudflare/login do not false-positive.
    public static func classifyHTMLPageStatus(_ html: String, url: String = "", title: String = "") -> PageStatusClassification {
        func replaceRegex(_ input: String, _ pattern: String, with replacement: String = " ") -> String {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
                return input
            }
            let range = NSRange(input.startIndex..., in: input)
            return rx.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: replacement)
        }
        func matchesRegex(_ input: String, _ pattern: String) -> Bool {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
                return false
            }
            return rx.firstMatch(in: input, options: [], range: NSRange(input.startIndex..., in: input)) != nil
        }

        // 1. Strip inert blocks first so comments inside <pre>/<code> cannot swallow later markup.
        var preOrCodeLen = 0
        if let rx = try? NSRegularExpression(pattern: #"<(?:pre|code)\b[^>]*>(.*?)</(?:pre|code)>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(html.startIndex..., in: html)
            for m in rx.matches(in: html, options: [], range: range) where m.numberOfRanges > 1 {
                if let r = Range(m.range(at: 1), in: html) {
                    let stripped = replaceRegex(replaceRegex(String(html[r]), #"<[^>]+>"#), #"\s+"#).trimmingCharacters(in: .whitespacesAndNewlines)
                    preOrCodeLen += stripped.count
                }
            }
        }
        var active = html
        for tag in ["pre", "code", "template", "noscript", "textarea", "style"] {
            active = replaceRegex(active, "<\(tag)\\b[^>]*>.*?</\(tag)>")
        }
        // Strip HTML comments after inert containers.
        active = replaceRegex(active, #"<!--.*?-->"#)

        // Preserve <script src=...> URLs (quoted or unquoted) before stripping script body text.
        var scriptSrcs: [String] = []
        if let rx = try? NSRegularExpression(pattern: #"<script\b[^>]*\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#, options: [.caseInsensitive]) {
            let range = NSRange(active.startIndex..., in: active)
            for m in rx.matches(in: active, options: [], range: range) {
                for g in 1...3 where m.numberOfRanges > g {
                    if let r = Range(m.range(at: g), in: active) {
                        scriptSrcs.append(String(active[r]).lowercased())
                        break
                    }
                }
            }
        }
        active = replaceRegex(active, #"<script\b[^>]*>.*?</script>"#)

        // Remove simple hidden containers (inline display:none / visibility:hidden) before input scanning.
        for _ in 0..<4 {
            let next = replaceRegex(
                active,
                #"<(div|section|span|form|p|fieldset)\b[^>]*\bstyle\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["'][^>]*>(?:(?!<\1\b).)*?</\1>"#
            )
            if next == active { break }
            active = next
        }

        var pageTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if pageTitle.isEmpty, let rx = try? NSRegularExpression(pattern: #"<title\b[^>]*>(.*?)</title>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            if let m = rx.firstMatch(in: active, options: [], range: NSRange(active.startIndex..., in: active)),
               m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: active) {
                pageTitle = String(active[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let lowerTitle = pageTitle.lowercased()
        let lowerActive = active.lowercased()
        let visibleText = replaceRegex(replaceRegex(active, #"<[^>]+>"#), #"\s+"#).trimmingCharacters(in: .whitespacesAndNewlines)
        let textLen = visibleText.count

        // 1. Challenge interstitial detection
        var challengeSignals: [String] = []
        if scriptSrcs.contains(where: { $0.contains("/cdn-cgi/challenge-platform/") || $0.contains("challenges.cloudflare.com") }) {
            challengeSignals.append("cloudflare_challenge_script")
        }
        if matchesRegex(lowerActive, #"id\s*=\s*["']challenge-form["']"#) || lowerActive.contains("/cdn-cgi/challenge-platform/") {
            challengeSignals.append("challenge_form")
        }
        if scriptSrcs.contains(where: { $0.contains("hcaptcha.com") || $0.contains("google.com/recaptcha") }) && textLen < 1200 {
            challengeSignals.append("captcha_script")
        }
        let challengeTitleHit = ["just a moment", "attention required", "verify you are human", "access denied"].contains { lowerTitle.contains($0) }
        if challengeTitleHit && textLen < 1200 {
            challengeSignals.append("challenge_title")
        }
        if !challengeSignals.isEmpty {
            return PageStatusClassification(
                status: "challenge",
                signals: challengeSignals,
                recoveryHint: "Bot/verification challenge detected. Stop and hand off to the human (NEEDS_HUMAN)."
            )
        }

        // 2. Login wall detection (per-<input> inspection avoids class="overflow-hidden" / aria-hidden="false" bugs)
        var hasPasswordInput = false
        var hasEmailOrUserInput = false
        if let inputRx = try? NSRegularExpression(pattern: #"<input\b[^>]*>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(active.startIndex..., in: active)
            for m in inputRx.matches(in: active, options: [], range: range) {
                guard let r = Range(m.range, in: active) else { continue }
                let tag = String(active[r])
                let isHiddenAttr = matchesRegex(tag, #"(?<![-\w])hidden(?=\s|$|=|/|>)"#)
                let isAriaHiddenTrue = matchesRegex(tag, #"\baria-hidden\s*=\s*["']?true["']?(?=[\s/>]|$)"#)
                let isStyleHidden = matchesRegex(tag, #"\bstyle\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["']"#)
                if isHiddenAttr || isAriaHiddenTrue || isStyleHidden { continue }
                if matchesRegex(tag, #"\btype\s*=\s*["']?password["']?(?=[\s/>]|$)"#) {
                    hasPasswordInput = true
                } else if matchesRegex(tag, #"\btype\s*=\s*["']?(?:email|text)["']?(?=[\s/>]|$)"#) {
                    hasEmailOrUserInput = true
                }
            }
        }
        let loginTitleHit = ["sign in", "log in", "login", "session expired"].contains { lowerTitle.contains($0) }
        var loginSignals: [String] = []
        if hasPasswordInput && textLen < 2000 {
            loginSignals.append("visible_password_input")
        }
        if loginTitleHit && textLen < 2000 && (hasPasswordInput || hasEmailOrUserInput) {
            loginSignals.append("login_title_with_auth_input")
        }
        if !loginSignals.isEmpty {
            return PageStatusClassification(
                status: "login_wall",
                signals: loginSignals,
                recoveryHint: "Authentication/login wall detected. Stop and ask the human to sign in (NEEDS_HUMAN)."
            )
        }

        // 3. Empty SPA shell detection
        let hasSPARoot = matchesRegex(lowerActive, #"\bid\s*=\s*["'](?:root|app|__next)["']"#)
        let hasScripts = html.lowercased().contains("<script")
        let hasContentElements = matchesRegex(lowerActive, #"<(?:h[1-3]|table|article)\b|<a\b[^>]*\bhref="#)
        if textLen < 40 && preOrCodeLen < 40 && !hasContentElements && (hasSPARoot || hasScripts) {
            return PageStatusClassification(
                status: "empty_shell",
                signals: hasSPARoot ? ["empty_spa_root"] : ["short_text_with_script"],
                recoveryHint: "Page appears to be an empty/unrendered SPA shell. Retry with wait_ready or higher timeout_ms / settle_ms."
            )
        }

        return PageStatusClassification(status: "ok", signals: [], recoveryHint: nil)
    }

    public static func extractPageScript(clean: Bool = true, structured: Bool = false) -> String {
        let cleanFlag = clean ? "true" : "false"
        let structuredFlag = structured ? "true" : "false"
        return """
        (() => {
          const CLEAN_MODE = \(cleanFlag);
          const STRUCTURED_MODE = \(structuredFlag);
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ error: 'BLOCKED_SCHEME' });
          }
          const rootCandidates = (typeof document.querySelectorAll === 'function') ? [...document.querySelectorAll('article, main, [role="main"]')] : [];
          const root = rootCandidates.find(el => !isBoilerplate(el) && ((el.innerText || '').trim().length >= 80)) || (typeof document.querySelector === 'function' ? (document.querySelector('article') || document.querySelector('main')) : null) || document.body;
          let hiddenNodesStripped = 0;
          function isBoilerplate(el) {
            if (!CLEAN_MODE || !el || el.nodeType !== 1) return false;
            const tag = (el.tagName || '').toUpperCase();
            if (tag === 'HEADER' || tag === 'NAV' || tag === 'FOOTER' || tag === 'ASIDE') return true;
            if (el.getAttribute) {
              const role = (el.getAttribute('role') || '').toLowerCase();
              if (role === 'banner' || role === 'navigation' || role === 'contentinfo') return true;
              const aria = (el.getAttribute('aria-label') || '').toLowerCase();
              if (aria.includes('rufus')) return true;
            }
            const idCls = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
            if (/(?:rufus|intercom|zendesk|drift-widget|drift-frame)/.test(idCls)) return true;
            return false;
          }
          function parseRGBA(raw) {
            if (!raw) return null;
            const s = String(raw).trim().toLowerCase();
            if (s === 'transparent') return [0, 0, 0, 0];
            const m = s.match(/rgba?\\(\\s*([\\d.]+)\\s*,\\s*([\\d.]+)\\s*,\\s*([\\d.]+)(?:\\s*,\\s*([\\d.]+))?\\s*\\)/);
            if (!m) return null;
            return [parseFloat(m[1]), parseFloat(m[2]), parseFloat(m[3]), m[4] === undefined ? 1 : parseFloat(m[4])];
          }
          function effectiveBgColor(el) {
            let cur = el;
            let hops = 0;
            while (cur && cur.nodeType === 1 && hops < 64) {
              if (typeof window.getComputedStyle === 'function') {
                const cs = window.getComputedStyle(cur);
                if (cs && cs.backgroundImage && cs.backgroundImage !== 'none') return null;
                const bg = cs ? parseRGBA(cs.backgroundColor) : null;
                if (bg && bg[3] >= 0.85) return bg;
              }
              cur = cur.parentElement;
              hops++;
            }
            return null;
          }
          function isHiddenElement(el) {
            if (!el || el.nodeType !== 1) return false;
            const tag = (el.tagName || '').toUpperCase();
            if (tag === 'STYLE' || tag === 'SCRIPT' || tag === 'NOSCRIPT' || tag === 'TEMPLATE') return true;
            if (el.getAttribute && el.getAttribute('aria-hidden') === 'true') return true;
            if (el.hidden) return true;
            if (typeof window.getComputedStyle === 'function') {
              const s = window.getComputedStyle(el);
              if (s) {
                if (s.display === 'none' || s.visibility === 'hidden') return true;
                const op = parseFloat(s.opacity);
                if (!isNaN(op) && op < 0.05) return true;
                const fs = parseFloat(s.fontSize);
                if (!isNaN(fs) && fs < 2) return true;
                const clip = (s.clip || '').replace(/\\s+/g, '').toLowerCase();
                if (clip === 'rect(0px,0px,0px,0px)' || clip === 'rect(0,0,0,0)') return true;
                const fg = parseRGBA(s.color);
                if (fg) {
                  if (fg[3] < 0.05) return true;
                  const bg = effectiveBgColor(el);
                  if (bg && Math.abs(fg[0] - bg[0]) <= 18 && Math.abs(fg[1] - bg[1]) <= 18 && Math.abs(fg[2] - bg[2]) <= 18) return true;
                }
                if (typeof el.getBoundingClientRect === 'function') {
                  const r = el.getBoundingClientRect();
                  if (s.overflow === 'hidden' && (r.width <= 1 || r.height <= 1)) return true;
                  const vh = window.innerHeight || 900;
                  const vw = window.innerWidth || 1280;
                  const sx = window.scrollX || 0;
                  const sy = window.scrollY || 0;
                  const docLeft = r.left + sx;
                  const docRight = r.right + sx;
                  const docTop = r.top + sy;
                  const docBottom = r.bottom + sy;
                  const docW = Math.max(vw, (document.documentElement && document.documentElement.scrollWidth) || 0, (document.body && document.body.scrollWidth) || 0);
                  const docH = Math.max(vh, (document.documentElement && document.documentElement.scrollHeight) || 0, (document.body && document.body.scrollHeight) || 0);
                  if (r.width > 0 && r.height > 0 && (docRight < -2000 || docLeft > docW + 5000 || docBottom < -2000 || docTop > docH + 5000)) return true;
                }
              }
            }
            return false;
          }
          function hasHiddenAncestor(el) {
            let cur = el;
            let depth = 0;
            while (cur && cur.nodeType === 1 && depth < 64) {
              if (isHiddenElement(cur)) return true;
              cur = cur.parentElement;
              depth++;
            }
            return false;
          }
          function hasBoilerplateAncestor(el) {
            if (!CLEAN_MODE) return false;
            let cur = el;
            let depth = 0;
            while (cur && cur.nodeType === 1 && cur !== root && depth < 64) {
              if (isBoilerplate(cur)) return true;
              cur = cur.parentElement;
              depth++;
            }
            return false;
          }
          const ogTitle = (document.querySelector('meta[property="og:title"]')?.content || '').trim();
          const ogDesc = (document.querySelector('meta[property="og:description"]')?.content || '').trim();
          const jsonLd = [];
          try {
            const scripts = document.querySelectorAll('script[type="application/ld+json"]');
            for (let i = 0; i < scripts.length && jsonLd.length < 3; i++) {
              const raw = JSON.parse(scripts[i].textContent || '{}');
              const arr = Array.isArray(raw) ? raw : (Array.isArray(raw['@graph']) ? raw['@graph'] : [raw]);
              for (const n of arr) {
                if (!n || typeof n !== 'object' || jsonLd.length >= 3) continue;
                jsonLd.push({
                  type: String(n['@type'] || '').slice(0, 60),
                  name: String(n.name || '').slice(0, 140),
                  startDate: String(n.startDate || '').slice(0, 60),
                  description: String(n.description || '').slice(0, 200)
                });
              }
            }
          } catch (_) {}
          function queryAllDeep(node, sel, limit) {
            const out = [];
            const walk = (n) => {
              if (!n || out.length >= limit) return;
              if (n.nodeType === 1 && n !== root && isBoilerplate(n)) return;
              if (n.nodeType === 1 && n.matches && n.matches(sel)) out.push(n);
              if (n.shadowRoot) walk(n.shadowRoot);
              if (n.tagName === 'IFRAME') {
                try { if (n.contentDocument && n.contentDocument.body) walk(n.contentDocument.body); } catch (_) {}
              }
              const kids = n.children || [];
              for (let i = 0; i < kids.length && out.length < limit; i++) walk(kids[i]);
            };
            walk(node);
            return out;
          }
          const autoTitleEl = CLEAN_MODE ? document.querySelector('[data-automation-id="title"]') : null;
          let h1 = '';
          if (autoTitleEl && !hasHiddenAncestor(autoTitleEl)) {
            h1 = (autoTitleEl.innerText || autoTitleEl.textContent || '').trim();
          }
          if (!h1) {
            const rootH1s = queryAllDeep(root, 'h1', 10).filter(el => !hasHiddenAncestor(el) && !hasBoilerplateAncestor(el));
            if (rootH1s.length > 0) {
              h1 = (rootH1s[0].innerText || rootH1s[0].textContent || '').trim();
            }
          }
          if (!h1) {
            const bodyH1s = (typeof document.querySelectorAll === 'function')
              ? [...document.querySelectorAll('h1')].filter(el => !hasHiddenAncestor(el) && !hasBoilerplateAncestor(el) && (el.innerText || el.textContent || '').trim().length > 0)
              : [];
            if (bodyH1s.length > 0) {
              h1 = (bodyH1s[0].innerText || bodyH1s[0].textContent || '').trim();
            } else if (typeof document.querySelector === 'function') {
              const fallbackH1 = document.querySelector('h1');
              h1 = (fallbackH1 && !hasHiddenAncestor(fallbackH1)) ? ((fallbackH1.innerText || fallbackH1.textContent || '').trim()) : '';
            }
          }
          function collectVisibleTextFromRoot(sr) {
            if (!sr) return '';
            const ownerDoc = sr.ownerDocument || document;
            if (!ownerDoc.createTreeWalker) return '';
            const parts = [];
            const tw = ownerDoc.createTreeWalker(sr, 4);
            let cur;
            while ((cur = tw.nextNode())) {
              const p = cur.parentElement;
              const pTag = p ? p.tagName : '';
              if (pTag === 'STYLE' || pTag === 'SCRIPT' || pTag === 'NOSCRIPT' || pTag === 'TEMPLATE') continue;
              const txt = (cur.nodeValue || '').trim();
              if (!txt) continue;
              if (p && hasBoilerplateAncestor(p)) continue;
              if (p && hasHiddenAncestor(p)) {
                hiddenNodesStripped++;
                continue;
              }
              parts.push(txt);
            }
            return parts.join(' ').trim();
          }
          function extractDeepText(node, limit) {
            let base = '';
            const ownerDoc = (node && node.ownerDocument) || document;
            if (node && ownerDoc && typeof ownerDoc.createTreeWalker === 'function') {
              base = collectVisibleTextFromRoot(node);
            } else {
              base = ((node && node.innerText) || '');
            }
            base = base.replace(/\\n{3,}/g, '\\n\\n');
            const shadowParts = [];
            const seenRoots = [];
            const walkShadow = (n) => {
              if (!n || shadowParts.join('\\n').length >= limit) return;
              if (n.nodeType === 1 && n !== root && isBoilerplate(n)) return;
              if (n.shadowRoot && !seenRoots.includes(n.shadowRoot)) {
                seenRoots.push(n.shadowRoot);
                const st = collectVisibleTextFromRoot(n.shadowRoot);
                if (st) shadowParts.push(st);
                walkShadow(n.shadowRoot);
              }
              if (n.tagName === 'IFRAME') {
                try {
                  if (n.contentDocument && n.contentDocument.body) {
                    const it = collectVisibleTextFromRoot(n.contentDocument.body);
                    if (it) shadowParts.push(it);
                    walkShadow(n.contentDocument.body);
                  }
                } catch (_) {}
              }
              const kids = n.children || [];
              for (let i = 0; i < kids.length; i++) walkShadow(kids[i]);
            };
            walkShadow(node);
            const combined = shadowParts.length ? (base + '\\n' + shadowParts.join('\\n')) : base;
            return combined.replace(/\\n{3,}/g, '\\n\\n').slice(0, limit);
          }
          const headings = queryAllDeep(root, 'h1,h2,h3', 30)
            .filter(h => !hasHiddenAncestor(h) && !hasBoilerplateAncestor(h))
            .map(h => (h.innerText || h.textContent || '').replace(/\\s+/g, ' ').trim())
            .filter(Boolean);
          const links = queryAllDeep(root, 'a[href]', 80)
            .filter(a => !hasHiddenAncestor(a) && !hasBoilerplateAncestor(a))
            .map(a => ({
              text: (a.innerText || a.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 120),
              href: a.href
            }))
            .filter(x => x.href && (x.href.startsWith('http://') || x.href.startsWith('https://')))
            .slice(0, 40);
          const text = extractDeepText(root, 12000);
          function isInertElement(el) {
            let cur = el;
            let depth = 0;
            while (cur && cur.nodeType === 1 && depth < 32) {
              const t = (cur.tagName || '').toUpperCase();
              if (t === 'PRE' || t === 'CODE' || t === 'TEMPLATE' || t === 'NOSCRIPT' || t === 'TEXTAREA' || t === 'SCRIPT' || t === 'STYLE') return true;
              cur = cur.parentElement;
              depth++;
            }
            return false;
          }
          function classifyPageStatus() {
            const titleLower = String(document.title || '').toLowerCase();
            const textLen = text.trim().length;
            const scriptSrcs = (typeof document.querySelectorAll === 'function')
              ? [...document.querySelectorAll('script[src]')].filter(s => !isInertElement(s.parentElement)).map(s => String(s.getAttribute('src') || '').toLowerCase())
              : [];
            const challengeSignals = [];
            if (scriptSrcs.some(s => s.includes('/cdn-cgi/challenge-platform/') || s.includes('challenges.cloudflare.com'))) {
              challengeSignals.push('cloudflare_challenge_script');
            }
            const chalForm = (typeof document.querySelector === 'function') ? document.querySelector('#challenge-form') : null;
            if (chalForm && !isInertElement(chalForm) && !hasHiddenAncestor(chalForm)) {
              challengeSignals.push('challenge_form');
            }
            if (textLen < 1200 && scriptSrcs.some(s => s.includes('hcaptcha.com') || s.includes('google.com/recaptcha'))) {
              challengeSignals.push('captcha_script');
            }
            if (textLen < 1200 && ['just a moment', 'attention required', 'verify you are human', 'access denied'].some(k => titleLower.includes(k))) {
              challengeSignals.push('challenge_title');
            }
            if (challengeSignals.length > 0) {
              return { page_status: 'challenge', page_status_signals: challengeSignals, recovery_hint: 'Bot/verification challenge detected. Stop and hand off to the human (NEEDS_HUMAN).' };
            }
            const pwInputs = (typeof document.querySelectorAll === 'function')
              ? [...document.querySelectorAll('input[type="password"]')].filter(el => !isInertElement(el) && !hasHiddenAncestor(el))
              : [];
            const authInputs = (typeof document.querySelectorAll === 'function')
              ? [...document.querySelectorAll('input[type="email"], input[type="password"], input[type="text"]')].filter(el => !isInertElement(el) && !hasHiddenAncestor(el))
              : [];
            const loginTitle = ['sign in', 'log in', 'login', 'session expired'].some(k => titleLower.includes(k));
            const loginSignals = [];
            if (pwInputs.length > 0 && textLen < 2000) loginSignals.push('visible_password_input');
            if (loginTitle && textLen < 2000 && authInputs.length > 0) loginSignals.push('login_title_with_auth_input');
            if (loginSignals.length > 0) {
              return { page_status: 'login_wall', page_status_signals: loginSignals, recovery_hint: 'Authentication/login wall detected. Stop and ask the human to sign in (NEEDS_HUMAN).' };
            }
            const hasSpaRoot = (typeof document.querySelector === 'function') && Boolean(document.querySelector('#root, #app, #__next'));
            const hasScripts = (typeof document.querySelectorAll === 'function') && document.querySelectorAll('script').length > 0;
            const tableCount = (typeof document.querySelectorAll === 'function') ? document.querySelectorAll('table').length : 0;
            if (textLen < 40 && headings.length === 0 && links.length === 0 && tableCount === 0 && (hasSpaRoot || hasScripts)) {
              return { page_status: 'empty_shell', page_status_signals: [hasSpaRoot ? 'empty_spa_root' : 'short_text_with_script'], recovery_hint: 'Page appears to be an empty/unrendered SPA shell. Retry with wait_ready or settle_ms.' };
            }
            return { page_status: 'ok' };
          }
          const outObj = {
            url: location.href || '',
            title: document.title || '',
            h1,
            og_title: ogTitle,
            og_description: ogDesc,
            json_ld: jsonLd,
            headings,
            links,
            hidden_nodes_stripped: hiddenNodesStripped,
            text,
            ...classifyPageStatus()
          };
          if (STRUCTURED_MODE) {
            const secretKeyRx = /(token|secret|password|passwd|auth|cookie|session|api[_-]?key|access[_-]?key|private[_-]?key|credential|bearer|jwt|csrf|xsrf)/i;
            const redactSecrets = (val, depth = 0, ancestors = new Set()) => {
              if (val === null || val === undefined || typeof val !== 'object') return val;
              if (ancestors.has(val)) return '[CIRCULAR]';
              if (depth >= 8) return '[MAX_DEPTH]';
              ancestors.add(val);
              try {
                if (Array.isArray(val)) return val.slice(0, 50).map(v => redactSecrets(v, depth + 1, ancestors));
                const cleanObj = {};
                const keys = Object.keys(val);
                for (let i = 0; i < keys.length && i < 80; i++) {
                  const k = keys[i];
                  if (secretKeyRx.test(k)) continue;
                  cleanObj[k] = redactSecrets(val[k], depth + 1, ancestors);
                }
                return cleanObj;
              } finally {
                ancestors.delete(val);
              }
            };
            let hydrationState = null;
            let hydrationPreview = null;
            let hydrationTruncated = false;
            let hydrationTotalChars = 0;
            const hydParts = {};
            try {
              const nextEl = document.querySelector && document.querySelector('script#__NEXT_DATA__');
              if (nextEl && nextEl.textContent) {
                hydParts.__NEXT_DATA__ = redactSecrets(JSON.parse(nextEl.textContent));
              }
            } catch (_) {}
            try {
              const jsonScripts = document.querySelectorAll ? [...document.querySelectorAll('script[type="application/json"][id]')] : [];
              let extra = 0;
              for (const sc of jsonScripts) {
                if (extra >= 3 || sc.id === '__NEXT_DATA__') continue;
                if (sc.textContent && sc.textContent.trim()) {
                  hydParts[sc.id] = redactSecrets(JSON.parse(sc.textContent));
                  extra++;
                }
              }
            } catch (_) {}
            try {
              if (typeof window !== 'undefined') {
                if (window.__NUXT__ && typeof window.__NUXT__ === 'object') hydParts.__NUXT__ = redactSecrets(window.__NUXT__);
                if (window.__INITIAL_STATE__ && typeof window.__INITIAL_STATE__ === 'object') hydParts.__INITIAL_STATE__ = redactSecrets(window.__INITIAL_STATE__);
              }
            } catch (_) {}
            if (Object.keys(hydParts).length > 0) {
              try {
                const rawHyd = JSON.stringify(hydParts);
                hydrationTotalChars = rawHyd.length;
                if (rawHyd.length <= 16000) {
                  hydrationState = hydParts;
                } else {
                  hydrationState = null;
                  hydrationPreview = rawHyd.slice(0, 16000);
                  hydrationTruncated = true;
                }
              } catch (_) {
                hydrationState = null;
              }
            }
            const microdata = [];
            const mdItems = document.querySelectorAll ? [...document.querySelectorAll('[itemscope][itemtype]')] : [];
            for (let i = 0; i < mdItems.length && microdata.length < 10; i++) {
              const it = mdItems[i];
              if (hasHiddenAncestor(it) || hasBoilerplateAncestor(it)) continue;
              const props = {};
              const propEls = it.querySelectorAll ? [...it.querySelectorAll('[itemprop]')] : [];
              for (const pe of propEls) {
                if (pe.closest && pe.closest('[itemscope]') !== it) continue;
                const name = (pe.getAttribute && pe.getAttribute('itemprop')) || '';
                if (!name) continue;
                const v = (pe.getAttribute && (pe.getAttribute('content') || pe.getAttribute('datetime') || pe.getAttribute('href'))) || (pe.innerText || pe.textContent || '').trim();
                if (v !== '' && props[name] === undefined) props[name] = String(v).slice(0, 300);
              }
              if (Object.keys(props).length > 0) {
                microdata.push({ type: String(it.getAttribute('itemtype') || '').slice(0, 120), props });
              }
            }
            const tables = [];
            const tblEls = document.querySelectorAll ? [...document.querySelectorAll('table')] : [];
            for (let i = 0; i < tblEls.length && tables.length < 5; i++) {
              const tb = tblEls[i];
              if (hasHiddenAncestor(tb) || hasBoilerplateAncestor(tb)) continue;
              const trEls = tb.querySelectorAll ? [...tb.querySelectorAll('tr')] : [];
              if (trEls.length === 0) continue;
              const firstCells = trEls[0].querySelectorAll ? [...trEls[0].querySelectorAll('th,td')] : [];
              const hasTh = trEls[0].querySelectorAll ? trEls[0].querySelectorAll('th').length > 0 : false;
              const headers = hasTh ? firstCells.slice(0, 16).map(c => (c.innerText || c.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 80)) : [];
              const dataRows = [];
              const startRow = hasTh ? 1 : 0;
              for (let r = startRow; r < trEls.length && dataRows.length < 25; r++) {
                const cells = trEls[r].querySelectorAll ? [...trEls[r].querySelectorAll('td,th')] : [];
                if (cells.length === 0) continue;
                dataRows.push(cells.slice(0, 16).map(c => (c.innerText || c.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 200)));
              }
              if (headers.length > 0 || dataRows.length > 0) {
                tables.push({ headers, rows: dataRows, row_count: Math.max(0, trEls.length - startRow) });
              }
            }
            const tiers = [];
            if (hydrationState !== null || hydrationPreview !== null) tiers.push('hydration_state');
            if (jsonLd.length > 0) tiers.push('json_ld');
            if (microdata.length > 0) tiers.push('microdata');
            if (tables.length > 0) tiers.push('table');
            if (text.trim().length > 0) tiers.push('text_only');
            outObj.hydration_state = hydrationState;
            if (hydrationTruncated) {
              outObj.hydration_truncated = true;
              outObj.hydration_preview = hydrationPreview;
              outObj.hydration_total_chars = hydrationTotalChars;
            }
            outObj.microdata = microdata;
            outObj.tables = tables;
            outObj.source_tiers = tiers;
          }
          return JSON.stringify(outObj);
        })()
        """
    }

    /// Safe built-in read-only article/page extractor returning structured title, headings, links, and text (including open Shadow DOM & same-origin iframes).
    /// Default hard response ceiling (2 MiB) matching NOCA's explicit `RESPONSE_TOO_LARGE` cap.
    public static var defaultMaxResponseBytes: Int {
        if let raw = TandemEnv.get("TANDEM_MAX_RESPONSE_BYTES", legacy: "AGY_CU_MAX_RESPONSE_BYTES"),
           let parsed = Int(raw), parsed >= 1024 {
            return parsed
        }
        return 2_097_152
    }

    /// Enforce an explicit UTF-8 byte ceiling, throwing `CUError(.responseTooLarge, ...)` instead of silently truncating.
    @discardableResult
    public static func enforceByteLimit(_ text: String, maxBytes: Int, source: String) throws -> String {
        guard maxBytes > 0 else {
            throw CUError(.invalidParams, "\(source) max_bytes must be > 0 (got \(maxBytes)).", details: ["source": source, "max_bytes": maxBytes])
        }
        let actual = text.utf8.count
        if actual > maxBytes {
            throw CUError(
                .responseTooLarge,
                "\(source) payload exceeded \(maxBytes)-byte cap (\(actual) bytes).",
                details: ["source": source, "max_bytes": maxBytes, "actual_bytes": actual]
            )
        }
        return text
    }

    public func extractPage(
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        clean: Bool = true,
        structured: Bool = false,
        maxBytes: Int? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.extractPageScript(clean: clean, structured: structured)
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        let limit = maxBytes ?? ChromeBridge.defaultMaxResponseBytes
        try ChromeBridge.enforceByteLimit(execResult.payload, maxBytes: limit, source: "extract_page")
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            var fallback: [String: Any] = [
                "ok": true,
                "action": "extract_page",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
            if let tid = execResult.tabId { fallback["tab_id"] = tid }
            if let wid = execResult.chromeWindowId { fallback["chrome_window_id"] = wid }
            return fallback
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside extract_page.")
        }
        if let text = parsed["text"] as? String {
            try ChromeBridge.enforceByteLimit(text, maxBytes: limit, source: "extract_page")
        }
        parsed["ok"] = true
        parsed["action"] = "extract_page"
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public static func evalWrapperJS(_ userJS: String, expectedDomHash: String? = nil, evalArgsJSON: String? = nil) -> String {
        let trimmed = userJS.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let preCheck: String = expected.isEmpty ? "" : """
            const __expectedDomHash = \(ChromeBridge.jsStringLiteral(expected));
            const __actualDomHash = __agyDomHash();
            if (__actualDomHash !== __expectedDomHash) {
              return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: __expectedDomHash, actual_dom_hash: __actualDomHash });
            }
        """
        let argsBinding: String = evalArgsJSON.map { "    const args = \($0);\n" } ?? ""
        return """
        (() => {
          try {
            const href = (typeof location !== 'undefined' && location.href ? location.href : '').toLowerCase();
            if (!href.startsWith('http://') && !href.startsWith('https://')) {
              return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
            }
            \(ChromeBridge.domHashHelperJS)
        \(preCheck)
        \(argsBinding)    const __r = (() => { return (
        \(trimmed)
            ); })();
            if (__r && typeof __r.then === 'function') {
              return JSON.stringify({ ok: false, error: 'ASYNC_PROMISE_UNSUPPORTED' });
            }
            let __domHashAfter = '';
            try { __domHashAfter = __agyDomHash(); } catch (_) {}
            return JSON.stringify({ ok: true, dom_hash: __domHashAfter, result: __r === undefined ? null : __r });
          } catch (__e) {
            return JSON.stringify({ ok: false, error: 'JS_EXCEPTION', message: __e ? (String(__e) + (__e.stack ? '\\n' + __e.stack : '')) : 'Unknown JS error' });
          }
        })()
        """
    }

    public func evalJS(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil,
        evalArgs: Any? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        if case .failure(let err) = ChromeBridge.validateJavaScript(js) {
            throw err
        }

        let evalArgsJSON = try evalArgs.map { try ChromeBridge.serializeEvalArgs($0) }
        let wrapped = ChromeBridge.evalWrapperJS(js, expectedDomHash: expectedDomHash, evalArgsJSON: evalArgsJSON)
        // Fast path: only use CDP shortcut when caller did not specify explicit tab/window identity
        // and needle uniquely matches a target URL outside query/fragment.
        if tabId == nil && windowIndex == nil && tabIndex == nil,
           ChromeCDPClient.isEnabled,
           let needle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines),
           !needle.isEmpty,
           cdpClient.isEndpointReachable(),
           let targets = cdpClient.listTargets(),
           case let matches = targets.filter({ Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) }),
           matches.count == 1,
           case .success = ChromeBridge.validateTargetURL(matches[0].url),
           !ChromeBridge.isRestrictedOrSensitiveTab(title: matches[0].title, url: matches[0].url) {
            let cdpRes = cdpClient.evaluate(target: matches[0], expression: wrapped, timeoutSec: 5.0)
            if cdpRes.ok, let jsonStr = cdpRes.value as? String,
               let data = jsonStr.data(using: .utf8),
               var parsed = JSONCodec.parseObject(data) {
                if (parsed["error"] as? String) == "DOM_HASH_MISMATCH" {
                    let exp = parsed["expected_dom_hash"] as? String ?? ""
                    let act = parsed["actual_dom_hash"] as? String ?? ""
                    throw CUError(
                        .stateMismatch,
                        "Chrome DOM changed before eval (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                        details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                    )
                }
                if parsed["error"] == nil {
                    parsed["action"] = "eval"
                    parsed["backend"] = "cdp"
                    parsed["url"] = matches[0].url
                    parsed["title"] = matches[0].title
                    return parsed
                }
            }
        }
        let execResult = try executeAtomicJS(wrapped, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            let preview = execResult.payload.isEmpty ? "<empty>" : String(execResult.payload.prefix(200))
            throw CUError(.actionFailed, "cu_chrome eval failed or returned non-JSON payload: \(preview)")
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome eval.")
            }
            if errTag == "DOM_HASH_MISMATCH" {
                let exp = parsed["expected_dom_hash"] as? String ?? ""
                let act = parsed["actual_dom_hash"] as? String ?? ""
                throw CUError(
                    .stateMismatch,
                    "Chrome DOM changed before eval (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                    details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                )
            }
            if errTag == "ASYNC_PROMISE_UNSUPPORTED" {
                throw CUError(.invalidParams, "cu_chrome eval received an async Promise; only synchronous expressions are supported.")
            }
            if errTag == "JS_EXCEPTION" {
                let msg = parsed["message"] as? String ?? "JavaScript exception"
                throw CUError(.actionFailed, "cu_chrome eval threw JS exception: \(msg)")
            }
            throw CUError(.actionFailed, "cu_chrome eval error: \(errTag)")
        }
        parsed["action"] = "eval"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public static func buildExpectVerificationJS(_ spec: ChromeExpectSpec, runId: String = UUID().uuidString) -> String {
        let urlNeedle = ChromeBridge.jsStringLiteral(spec.urlContains ?? "")
        let titleNeedle = ChromeBridge.jsStringLiteral(spec.titleContains ?? "")
        let selExists = ChromeBridge.jsStringLiteral(spec.selectorExists ?? "")
        let selAbsent = ChromeBridge.jsStringLiteral(spec.selectorAbsent ?? "")
        let selCountSel = ChromeBridge.jsStringLiteral(spec.selectorCountSelector ?? "")
        let selCountExact = spec.selectorCountExact.map(String.init) ?? "null"
        let selCountMin = spec.selectorCountMin.map(String.init) ?? "null"
        let selCountMax = spec.selectorCountMax.map(String.init) ?? "null"
        let textContains = ChromeBridge.jsStringLiteral(spec.textContains ?? "")
        let textAbsent = ChromeBridge.jsStringLiteral(spec.textAbsent ?? "")
        let settleMsJS = spec.settleMs.map(String.init) ?? "null"
        let runIdJS = ChromeBridge.jsStringLiteral(runId)
        return """
        (() => {
          const href = (typeof location !== 'undefined' && location.href ? location.href : '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
          }
          \(ChromeBridge.domHashHelperJS)
          const collectRoots = (root, out = []) => {
            if (!root || out.includes(root)) return out;
            out.push(root);
            const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (const el of all) {
              if (el.shadowRoot) collectRoots(el.shadowRoot, out);
              if (el.tagName === 'IFRAME') {
                try { if (el.contentDocument) collectRoots(el.contentDocument, out); } catch (_) {}
              }
            }
            return out;
          };
          const queryAllDeep = (sel) => {
            if (!sel) return [];
            const roots = collectRoots(document, []);
            const res = [];
            for (const r of roots) {
              if (r.querySelectorAll) {
                for (const el of r.querySelectorAll(sel)) res.push(el);
              }
            }
            return res;
          };
          const urlCur = String((typeof location !== 'undefined' && location.href) || '');
          const titleCur = String((typeof document !== 'undefined' && document.title) || '');
          const bodyText = String((document.body && document.body.innerText) || '');
          const failed = [];
          const evidence = { url: urlCur, title: titleCur, dom_hash: __agyDomHash() };

          try {
            const urlNeedle = \(urlNeedle);
            if (urlNeedle && !urlCur.toLowerCase().includes(urlNeedle.toLowerCase())) {
              failed.push('url_contains');
            }
            const titleNeedle = \(titleNeedle);
            if (titleNeedle && !titleCur.toLowerCase().includes(titleNeedle.toLowerCase())) {
              failed.push('title_contains');
            }
            const selExists = \(selExists);
            if (selExists) {
              const existsCount = queryAllDeep(selExists).length;
              evidence.selector_exists = existsCount > 0;
              if (existsCount === 0) failed.push('selector_exists');
            }
            const selAbsent = \(selAbsent);
            if (selAbsent) {
              const absentCount = queryAllDeep(selAbsent).length;
              evidence.selector_absent = absentCount === 0;
              if (absentCount > 0) failed.push('selector_absent');
            }
            const selCountSel = \(selCountSel);
            if (selCountSel) {
              const cnt = queryAllDeep(selCountSel).length;
              evidence.selector_count = cnt;
              const exact = \(selCountExact);
              const minV = \(selCountMin);
              const maxV = \(selCountMax);
              if (exact !== null && cnt !== exact) failed.push('selector_count.exact');
              if (minV !== null && cnt < minV) failed.push('selector_count.min');
              if (maxV !== null && cnt > maxV) failed.push('selector_count.max');
            }
            const textContains = \(textContains);
            if (textContains) {
              const matched = bodyText.toLowerCase().includes(textContains.toLowerCase());
              evidence.text_matched = matched;
              if (!matched) failed.push('text_contains');
            }
            const textAbsent = \(textAbsent);
            if (textAbsent) {
              const found = bodyText.toLowerCase().includes(textAbsent.toLowerCase());
              evidence.text_absent = !found;
              if (found) failed.push('text_absent');
            }
            const settleMs = \(settleMsJS);
            const expectRunId = \(runIdJS);
            if (settleMs !== null && typeof window !== 'undefined') {
              const nowPerf = (typeof performance !== 'undefined' && typeof performance.now === 'function') ? performance.now() : Date.now();
              if (window.__tandemSettleRunId !== expectRunId) {
                window.__tandemSettleRunId = expectRunId;
                window.__tandemLastMutation = nowPerf;
              }
              if (!window.__tandemMutationObs && typeof MutationObserver !== 'undefined' && document.documentElement) {
                try {
                  const obs = new MutationObserver(() => {
                    window.__tandemLastMutation = (typeof performance !== 'undefined' && typeof performance.now === 'function') ? performance.now() : Date.now();
                  });
                  obs.observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['class', 'hidden', 'aria-expanded', 'aria-busy', 'disabled', 'data-state'] });
                  window.__tandemMutationObs = obs;
                } catch (_) {}
              } else if (typeof window.__tandemLastMutation !== 'number') {
                window.__tandemLastMutation = nowPerf;
              }
              const idleMs = Math.max(0, Math.round(nowPerf - window.__tandemLastMutation));
              evidence.mutation_idle_ms = idleMs;
              if (idleMs < settleMs) {
                failed.push('settle_ms');
              } else if (window.__tandemMutationObs) {
                try { window.__tandemMutationObs.disconnect(); } catch (_) {}
                window.__tandemMutationObs = null;
              }
            }
            return JSON.stringify({ ok: failed.length === 0, failed_checks: failed, evidence });
          } catch (__e) {
            return JSON.stringify({ ok: false, error: 'INVALID_SELECTOR', message: __e ? String(__e) : 'SyntaxError' });
          }
        })()
        """
    }

    public func verifyExpect(
        _ spec: ChromeExpectSpec,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        let runId = UUID().uuidString
        let js = ChromeBridge.buildExpectVerificationJS(spec, runId: runId)
        let deadline = Date().addingTimeInterval(Double(spec.timeoutMs) / 1000.0)
        var lastFailed: [String] = []
        var lastEvidence: [String: Any] = [:]

        repeat {
            let execResult = try executeAtomicJS(
                js,
                windowIndex: windowIndex,
                tabIndex: tabIndex,
                tabId: tabId,
                expectedUrlContains: expectedUrlContains
            )
            guard let data = execResult.payload.data(using: .utf8),
                  let parsed = JSONCodec.parseObject(data) else {
                throw CUError(.actionFailed, "Unexpected expect verification payload from Chrome.")
            }
            if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme during expect verification.")
            }
            if (parsed["error"] as? String) == "INVALID_SELECTOR" {
                let msg = parsed["message"] as? String ?? "SyntaxError"
                throw CUError(.invalidParams, "Invalid CSS selector in expect: \(msg)")
            }
            lastEvidence = (parsed["evidence"] as? [String: Any]) ?? [:]
            if (parsed["ok"] as? Bool) == true {
                return lastEvidence
            }
            lastFailed = (parsed["failed_checks"] as? [String]) ?? ["unknown"]
            if Date() >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.15)
        } while true

        throw CUError(
            .predicateFailed,
            "Chrome expect postcondition failed: \(lastFailed.joined(separator: ", ")).",
            details: ["failed_checks": lastFailed, "evidence": lastEvidence]
        )
    }

    public static let maxUploadBytes = 25 * 1024 * 1024

    public static func inferMimeType(forPath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "md": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2 else {
            return "\"\""
        }
        return String(str.dropFirst().dropLast())
    }

    /// Reads the JS payload from a local UTF-8 file so multi-megabyte `upload_file` payloads
    /// execute in one single background Apple Event without hitting macOS `ARG_MAX` limits.
    public static func atomicJSFileScript() -> String {
        let badList = chromeSensitiveAppleScriptList()
        return """
        on run argv
            set jsPath to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            set jsCode to read (POSIX file jsPath) as «class utf8»
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                set t to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        try
                            set t to tab id tIdStr of w
                            set targetWin to w
                            set foundTab to true
                            exit repeat
                        end try
                    end repeat
                    if not foundTab then
                        repeat with w in windows
                            repeat with tItem in tabs of w
                                if ((id of tItem) as text) = tIdStr then
                                    set targetWin to w
                                    set t to tItem
                                    set foundTab to true
                                    exit repeat
                                end if
                            end repeat
                            if foundTab then exit repeat
                        end repeat
                    end if
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set t to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set t to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of t) as text
                set u to URL of t
                set rawTtl to title of t
                set us to character id 31
                set AppleScript's text item delimiters to us
                set ttlParts to text items of rawTtl
                set AppleScript's text item delimiters to " "
                set ttl to ttlParts as text
                set AppleScript's text item delimiters to ""
                if expNeedle is not "" then
                    ignoring case
                        if u does not contain expNeedle then
                            return "EXPECTED_URL_MISMATCH" & us & u & us & expNeedle & us & ttl
                        end if
                    end ignoring
                end if
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & u & us & "NON_HTTP_SCHEME" & us & ttl
                    end if
                    repeat with badPat in \(badList)
                        if (u contains badPat) or (ttl contains badPat) then
                            set isPubExempt to false
                            if badPat = "1password" then
                                if ((u starts with "https://www.1password.com/") or (u starts with "https://support.1password.com/") or (u starts with "https://blog.1password.com/") or (u starts with "https://developer.1password.com/") or (u starts with "https://releases.1password.com/") or (u starts with "https://status.1password.com/")) and (not (u contains "/vault")) and (not (u contains "/passwords")) and (not (ttl contains "vault")) then
                                    set isPubExempt to true
                                end if
                            else if badPat = "bitwarden" then
                                if ((u starts with "https://www.bitwarden.com/") or (u starts with "https://bitwarden.com/") or (u starts with "https://support.bitwarden.com/") or (u starts with "https://blog.bitwarden.com/") or (u starts with "https://docs.bitwarden.com/")) and (not (u contains "/vault")) and (not (u contains "/passwords")) and (not (ttl contains "vault")) then
                                    set isPubExempt to true
                                end if
                            end if
                            if not isPubExempt then
                                return "PRECHECK_SENSITIVE" & us & u & us & badPat & us & ttl
                            end if
                        end if
                    end repeat
                end ignoring
                set reFound to false
                try
                    set t to tab id matchedTabId of targetWin
                    set reFound to true
                end try
                if not reFound then
                    repeat with w in windows
                        try
                            set t to tab id matchedTabId of w
                            set reFound to true
                            exit repeat
                        end try
                    end repeat
                end if
                if not reFound then
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = matchedTabId then
                                set t to tItem
                                set reFound to true
                                exit repeat
                            end if
                        end repeat
                        if reFound then exit repeat
                    end repeat
                end if
                if not reFound then error "Chrome tab vanished before JS execution."
                set jsOut to execute t javascript jsCode
                if jsOut is missing value then set jsOut to ""
                return "OK" & us & matchedWinId & us & matchedTabId & us & u & us & ttl & us & jsOut
            end tell
        end run
        """
    }

    private func executeAtomicJSFromFile(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        timeoutSec: Double = 15.0
    ) throws -> (title: String, url: String, payload: String, chromeWindowId: Int?, tabId: Int?) {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tandem-upload-\(UUID().uuidString).js")
        guard let jsData = js.data(using: .utf8),
              FileManager.default.createFile(atPath: tmpURL.path, contents: jsData, attributes: [.posixPermissions: 0o600]) else {
            throw CUError(.actionFailed, "Failed to create temporary JS file for Chrome upload.")
        }
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let tId = max(0, tabId ?? 0)
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Direct C Mach-port Apple Event fast path (~15-31ms vs ~240ms OSAKit) when tab_id + win_id are cached.
        if tId > 0, let winId = cachedWindowId(forTabId: tId), let pid = resolveDirectChromePid() {
            let t0 = CFAbsoluteTimeGetCurrent()
            var urlPtr: UnsafeMutablePointer<CChar>?
            var status: Int32 = 0
            let infoRC = tandem_ae_chrome_get_tab_info(pid, Int64(winId), Int64(tId), 4000, &urlPtr, nil, &status)
            let url = urlPtr.map { String(cString: $0) } ?? ""
            let title = ""
            if let urlPtr { tandem_fast_free(urlPtr) }
            if infoRC == 0 {
                if !expNeedle.isEmpty && !url.lowercased().contains(expNeedle.lowercased()) {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(expNeedle)'.")
                }
                do {
                    try enforceTabSafety(title: "", url: url)
                } catch {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw error
                }
                var outPtr: UnsafeMutablePointer<CChar>?
                var execStatus: Int32 = 0
                let execRC = js.withCString { jsPtr in
                    tandem_ae_chrome_exec_js(pid, Int64(winId), Int64(tId), jsPtr, 5000, &outPtr, &execStatus)
                }
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                if execRC == 0 {
                    let payload = outPtr.map { String(cString: $0) } ?? ""
                    if let outPtr { tandem_fast_free(outPtr) }
                    setLastAppleScriptBackend("direct_ae")
                    return (title, url, payload, winId, tId)
                }
                if let outPtr { tandem_fast_free(outPtr) }
                if !ChromeBridge.shouldFallbackDirectAEExec(osStatus: execStatus) {
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(
                        .actionFailed,
                        "Chrome JS execution timed out after 5s (direct_ae errAETimeout -1712; side-effect status uncertain — not re-running via AppleScript to avoid duplicate side effects).",
                        details: ["dispatch_status": "uncertain", "osstatus": Int(execStatus), "backend": "direct_ae"]
                    )
                }
                invalidateTabWindow(tabId: tId)
            } else {
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                invalidateTabWindow(tabId: tId)
            }
        }

        let res = try runAppleScript(
            ChromeBridge.atomicJSFileScript(),
            args: [tmpURL.path, String(wIdx), String(tIdx), String(tId), expNeedle],
            timeoutSec: timeoutSec
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let rawOut = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let usChar = Character(UnicodeScalar(31))
        let isOK = rawOut.hasPrefix("OK\(usChar)")
        let parts = rawOut
            .split(separator: usChar, maxSplits: isOK ? 5 : 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= (isOK ? 6 : 4) else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let resolvedWinId = isOK ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil
        let resolvedTabId = isOK ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil
        if let rw = resolvedWinId, let rt = resolvedTabId {
            cacheTabWindow(tabId: rt, chromeWindowId: rw)
        }
        let chromeWinId = resolvedWinId
        let url = isOK ? parts[3] : parts[1]
        let title = isOK ? parts[4] : parts[3]
        let payload = isOK ? parts[5] : parts[2]

        if status == "EXPECTED_URL_MISMATCH" {
            throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(payload)'.")
        }
        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before file upload.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload, chromeWinId, resolvedTabId)
    }

    /// Populate a local `<input type="file">` (or drag-and-drop dropzone via `dropSelector`) inside a Chrome tab
    /// (including open Shadow DOM & same-origin iframes) directly via `DataTransfer` + `File` without opening `NSOpenPanel` or stealing window focus.
    public func uploadFile(
        path rawPath: String,
        selector: String? = nil,
        triggerSelector: String? = nil,
        dropSelector: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            throw CUError(.invalidParams, "cu_chrome(action:'upload_file') requires non-empty path.")
        }

        let expandedURL = URL(fileURLWithPath: (trimmedPath as NSString).expandingTildeInPath).standardizedFileURL
        let resolvedURL = expandedURL.resolvingSymlinksInPath()
        if let sensitive = SecurityPolicy.isSensitiveFilePath(expandedURL.path) ?? SecurityPolicy.isSensitiveFilePath(resolvedURL.path) {
            throw CUError(.needsHuman, sensitive, details: ["path": expandedURL.path])
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw CUError(.invalidParams, "Upload file does not exist (or is a directory) at '\(expandedURL.path)'.")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedURL.path)
        let fileType = attrs[.type] as? FileAttributeType
        guard fileType == .typeRegular else {
            throw CUError(.invalidParams, "Upload path '\(expandedURL.path)' is not a regular file (refusing special/device/FIFO node).")
        }
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize <= ChromeBridge.maxUploadBytes else {
            throw CUError(.invalidParams, "File '\(expandedURL.lastPathComponent)' (\(fileSize) bytes) exceeds max upload size of \(ChromeBridge.maxUploadBytes) bytes.")
        }

        let fileData = try Data(contentsOf: resolvedURL)
        let b64 = fileData.base64EncodedString()
        let fileName = expandedURL.lastPathComponent
        let mimeType = ChromeBridge.inferMimeType(forPath: expandedURL.path)
        let fileExt = expandedURL.pathExtension.lowercased()
        let trimmedSelector = selector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTrigger = triggerSelector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedDrop = dropSelector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let expectedDomHashTrimmed = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        // Fast CDP path for <input type="file"> (handles closed Shadow DOM without DataTransfer JS).
        // Only engage when no explicit tab/window identity is requested, no expectedDomHash guard is set,
        // and URL matches outside query/fragment.
        if tabId == nil && windowIndex == nil && tabIndex == nil && expectedDomHashTrimmed.isEmpty,
           !trimmedSelector.isEmpty && trimmedTrigger.isEmpty && trimmedDrop.isEmpty,
           ChromeCDPClient.isEnabled,
           let needle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines),
           !needle.isEmpty,
           cdpClient.isEndpointReachable(),
           let targets = cdpClient.listTargets(),
           case let matches = targets.filter({ Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) }),
           matches.count == 1,
           case .success = ChromeBridge.validateTargetURL(matches[0].url),
           !ChromeBridge.isRestrictedOrSensitiveTab(title: matches[0].title, url: matches[0].url) {
            let cdpUpload = cdpClient.setFileInputFiles(target: matches[0], selector: trimmedSelector, filePath: resolvedURL.path)
            if cdpUpload.ok {
                return [
                    "ok": true,
                    "action": "upload_file",
                    "backend": "cdp",
                    "method": "DOM.setFileInputFiles",
                    "path": expandedURL.path,
                    "file_name": fileName,
                    "size_bytes": fileSize,
                    "url": matches[0].url,
                    "title": matches[0].title
                ]
            }
        }

        let js = ChromeBridge.uploadFileScript(
            base64: b64,
            fileName: fileName,
            mimeType: mimeType,
            fileExt: fileExt,
            selector: trimmedSelector,
            triggerSelector: trimmedTrigger,
            dropSelector: trimmedDrop,
            expectedDomHash: expectedDomHashTrimmed
        )

        var execResult = try executeAtomicJSFromFile(
            js,
            windowIndex: windowIndex,
            tabIndex: tabIndex,
            tabId: tabId,
            expectedUrlContains: expectedUrlContains,
            timeoutSec: 15.0
        )
        guard var data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Unexpected upload_file response from Chrome.")
        }

        // Async-modal two-pass: if trigger_selector clicked a button that mounts <input type="file">
        // asynchronously (e.g., LinkedIn "Upload from computer" or X "Media" modal), poll briefly
        // WITHOUT re-clicking the trigger button.
        let triggerClicked = (parsed["used_trigger"] as? Bool) == true
        var triggerWaitMs: Double?
        if (parsed["error"] as? String) == "NO_FILE_INPUT" && triggerClicked {
            let pollJS = ChromeBridge.uploadFileScript(
                base64: b64,
                fileName: fileName,
                mimeType: mimeType,
                fileExt: fileExt,
                selector: trimmedSelector,
                triggerSelector: "",
                dropSelector: "",
                expectedDomHash: nil
            )
            let pollStart = CFAbsoluteTimeGetCurrent()
            for _ in 0..<8 {
                Thread.sleep(forTimeInterval: 0.1)
                execResult = try executeAtomicJSFromFile(
                    pollJS,
                    windowIndex: windowIndex,
                    tabIndex: tabIndex,
                    tabId: tabId,
                    expectedUrlContains: expectedUrlContains,
                    timeoutSec: 15.0
                )
                guard let nextData = execResult.payload.data(using: .utf8),
                      let nextParsed = JSONCodec.parseObject(nextData) else {
                    continue
                }
                data = nextData
                parsed = nextParsed
                parsed["used_trigger"] = true
                if (parsed["ok"] as? Bool) == true {
                    triggerWaitMs = ((CFAbsoluteTimeGetCurrent() - pollStart) * 1000.0).rounded()
                    break
                }
                if (parsed["error"] as? String) != "NO_FILE_INPUT" {
                    break
                }
            }
            if triggerWaitMs == nil {
                triggerWaitMs = ((CFAbsoluteTimeGetCurrent() - pollStart) * 1000.0).rounded()
            }
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome upload_file.")
            }
            if errTag == "DOM_HASH_MISMATCH" {
                let exp = parsed["expected_dom_hash"] as? String ?? ""
                let act = parsed["actual_dom_hash"] as? String ?? ""
                throw CUError(
                    .stateMismatch,
                    "Chrome DOM changed before upload_file (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                    details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                )
            }
            if errTag == "NO_FILE_INPUT" {
                var details: [String: Any] = [:]
                if let cands = parsed["candidates"] as? [[String: Any]], !cands.isEmpty {
                    details["candidates"] = cands
                }
                if let hint = parsed["hint"] as? String, !hint.isEmpty {
                    details["hint"] = hint
                }
                if triggerClicked {
                    details["used_trigger"] = true
                }
                if let triggerWaitMs {
                    details["trigger_wait_ms"] = triggerWaitMs
                }
                throw CUError(
                    .actionFailed,
                    "No <input type=\"file\"> found in target Chrome tab (including open Shadow DOM). Pass trigger_selector for an upload button, drop_selector for a dropzone, or cu_file_pick if an NSOpenPanel opened.",
                    details: details
                )
            }
            if errTag == "NO_DROP_TARGET" {
                throw CUError(.actionFailed, "No element matched drop_selector '\(trimmedDrop)' in target Chrome tab.")
            }
            if errTag == "JS_EXCEPTION" {
                let msg = parsed["message"] as? String ?? "JavaScript exception"
                throw CUError(.actionFailed, "Chrome upload_file threw JS exception: \(msg)")
            }
            throw CUError(.actionFailed, "Chrome upload_file failed: \(errTag)")
        }
        parsed["action"] = "upload_file"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let triggerWaitMs { parsed["trigger_wait_ms"] = triggerWaitMs }
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public static func uploadFileScript(
        base64: String,
        fileName: String,
        mimeType: String,
        fileExt: String,
        selector: String = "",
        triggerSelector: String = "",
        dropSelector: String = "",
        expectedDomHash: String? = nil
    ) -> String {
        let expectedDomHashTrimmed = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return """
        (() => {
          try {
            const href = (location.href || '').toLowerCase();
            if (!href.startsWith('http://') && !href.startsWith('https://')) {
              return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
            }
            \(ChromeBridge.domHashHelperJS)
            const expectedDomHash = \(ChromeBridge.jsStringLiteral(expectedDomHashTrimmed));
            if (expectedDomHash) {
              const actualDomHash = __agyDomHash();
              if (actualDomHash !== expectedDomHash) {
                return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedDomHash, actual_dom_hash: actualDomHash });
              }
            }
            const collectRoots = (root, out = []) => {
              if (!root || out.includes(root)) return out;
              out.push(root);
              const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
              for (const el of all) {
                if (el.shadowRoot) collectRoots(el.shadowRoot, out);
                if (el.tagName === 'IFRAME') {
                  try { if (el.contentDocument) collectRoots(el.contentDocument, out); } catch (_) {}
                }
              }
              return out;
            };
            const queryAllDeep = (sel) => {
              if (!sel) return [];
              const roots = collectRoots(document, []);
              const res = [];
              for (const r of roots) {
                if (r.querySelectorAll) {
                  for (const el of r.querySelectorAll(sel)) res.push(el);
                }
              }
              return res;
            };

            const selector = \(ChromeBridge.jsStringLiteral(selector));
            const triggerSelector = \(ChromeBridge.jsStringLiteral(triggerSelector));
            const dropSelector = \(ChromeBridge.jsStringLiteral(dropSelector));
            const fileName = \(ChromeBridge.jsStringLiteral(fileName));
            const mimeType = \(ChromeBridge.jsStringLiteral(mimeType));
            const fileExt = \(ChromeBridge.jsStringLiteral(fileExt));
            const b64 = \(ChromeBridge.jsStringLiteral(base64));

            const bin = atob(b64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            const file = new File([bytes], fileName, { type: mimeType, lastModified: Date.now() });
            const dt = new DataTransfer();
            dt.items.add(file);

            if (dropSelector) {
              const dropTarget = queryAllDeep(dropSelector)[0] || null;
              if (!dropTarget) {
                return JSON.stringify({ ok: false, error: 'NO_DROP_TARGET', count: 0 });
              }
              for (const evType of ['dragenter', 'dragover', 'drop']) {
                dropTarget.dispatchEvent(new DragEvent(evType, {
                  bubbles: true,
                  cancelable: true,
                  composed: true,
                  dataTransfer: dt
                }));
              }
              return JSON.stringify({
                ok: true,
                dom_hash: __agyDomHash(),
                file_name: fileName,
                mime_type: mimeType,
                byte_count: bytes.length,
                files_count: 1,
                input_accept: '',
                used_trigger: false,
                used_drop: true
              });
            }

            let captured = (window.__agyCapturedFileInput && window.__agyCapturedFileInput.tagName === 'INPUT' && window.__agyCapturedFileInput.type === 'file')
              ? window.__agyCapturedFileInput
              : null;
            let usedTrigger = false;

            if (triggerSelector) {
              const origClick = HTMLInputElement.prototype.click;
              HTMLInputElement.prototype.click = function() {
                if (this && this.type === 'file') {
                  captured = this;
                  window.__agyCapturedFileInput = this;
                  return;
                }
                return origClick.apply(this, arguments);
              };
              try {
                const trigEl = queryAllDeep(triggerSelector)[0];
                if (trigEl) {
                  usedTrigger = true;
                  trigEl.click();
                }
              } finally {
                HTMLInputElement.prototype.click = origClick;
              }
            }

            const allInputs = queryAllDeep('input[type="file"]');
            let target = captured;
            if (!target && selector) {
              target = queryAllDeep(selector).find(el => el.tagName === 'INPUT' && el.type === 'file') || null;
            }
            if (!target && allInputs.length > 0) {
              const mimePrefix = mimeType.includes('/') ? mimeType.split('/')[0] + '/*' : '';
              target = allInputs.find(el => {
                const acc = (el.accept || '').toLowerCase();
                if (!acc) return false;
                return acc.includes(mimeType.toLowerCase())
                  || (mimePrefix && acc.includes(mimePrefix))
                  || (fileExt && acc.includes('.' + fileExt));
              }) || allInputs[0];
            }

            if (!target) {
              const candidates = [];
              const matchRe = /upload|attach|choose file|browse|resume|cv|drop|drag/i;
              const seen = new Set();
              const addCand = (el) => {
                if (!el || seen.has(el) || candidates.length >= 6) return;
                const tag = (el.tagName || '').toLowerCase();
                const getAttr = (k) => (typeof el.getAttribute === 'function' ? el.getAttribute(k) : null);
                const cssEsc = (v) => String(v || '').replace(/\\\\/g, '\\\\\\\\').replace(/"/g, '\\\\"');
                const txt = String(getAttr('aria-label') || el.innerText || el.textContent || el.title || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
                if (tag === 'iframe' || matchRe.test(txt)) {
                  let hint = tag;
                  if (el.id) hint = '#' + cssEsc(el.id);
                  else if (getAttr('data-testid')) hint = '[data-testid="' + cssEsc(getAttr('data-testid')) + '"]';
                  else if (getAttr('aria-label')) hint = tag + '[aria-label="' + cssEsc(getAttr('aria-label').slice(0, 40)) + '"]';
                  else if (el.name) hint = tag + '[name="' + cssEsc(el.name) + '"]';
                  candidates.push({ tag, text: txt, selector_hint: hint });
                  seen.add(el);
                }
              };
              const cands = queryAllDeep('button, label, [role="button"], a, iframe, [data-testid*="upload" i], [data-testid*="drop" i]');
              for (const el of cands) {
                addCand(el);
                if (candidates.length >= 6) break;
              }
              return JSON.stringify({
                ok: false,
                error: 'NO_FILE_INPUT',
                count: 0,
                used_trigger: usedTrigger,
                candidates,
                hint: "Pass trigger_selector for an upload button, drop_selector for a dropzone, or cu_file_pick if an NSOpenPanel opened."
              });
            }

            let tempParent = null;
            if (!target.isConnected && document.body) {
              target.style.display = 'none';
              document.body.appendChild(target);
              tempParent = document.body;
            }
            try {
              const nativeFilesSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'files')?.set;
              if (nativeFilesSetter) {
                nativeFilesSetter.call(target, dt.files);
              } else {
                target.files = dt.files;
              }
              if (target._valueTracker && typeof target._valueTracker.setValue === 'function') {
                target._valueTracker.setValue('');
              }
              target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
              target.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
            } finally {
              if (tempParent && target.parentNode === tempParent) {
                tempParent.removeChild(target);
              }
            }
            window.__agyCapturedFileInput = null;

            return JSON.stringify({
              ok: true,
              dom_hash: __agyDomHash(),
              file_name: fileName,
              mime_type: mimeType,
              byte_count: bytes.length,
              files_count: target.files ? target.files.length : 0,
              input_accept: target.accept || '',
              used_trigger: usedTrigger,
              used_drop: false
            });
          } catch (err) {
            return JSON.stringify({ ok: false, error: 'JS_EXCEPTION', message: String(err && err.stack ? err.stack : err) });
          }
        })()
        """
    }

    // MARK: - Internal Helpers

    private static func isRestrictedOrSensitiveTab(title: String, url: String) -> Bool {
        if case .failure = validateTargetURL(url) {
            return true
        }
        return SecurityPolicy.sensitiveWindowReason(title: title, url: url) != nil
    }

    private func enforceTabSafety(title: String, url: String) throws {
        if case .failure(let err) = ChromeBridge.validateTargetURL(url) {
            throw err
        }
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: title, url: url) {
            throw CUError(.needsHuman, sensitive)
        }
    }

    /// Detects any open macOS `AXSheet` (e.g. NSOpenPanel) on Chrome with short AX timeout so `cu_chrome` fails fast instead of blocking Apple Events.
    public static func detectOpenModalSheet(chromePid: pid_t) -> String? {
        guard chromePid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(chromePid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        var winsObj: AnyObject?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsObj) == .success,
              let windows = winsObj as? [AXUIElement] else {
            return nil
        }

        func roleOf(_ el: AXUIElement) -> String? {
            var v: AnyObject?
            guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v) == .success else { return nil }
            return v as? String
        }

        func titleOf(_ el: AXUIElement) -> String? {
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                var v: AnyObject?
                if AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success,
                   let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty {
                    return s
                }
            }
            return nil
        }

        for win in windows {
            AXUIElementSetMessagingTimeout(win, 0.25)
            var sheetsObj: AnyObject?
            if AXUIElementCopyAttributeValue(win, "AXSheets" as CFString, &sheetsObj) == .success,
               let sheets = sheetsObj as? [AXUIElement] {
                if let firstSheet = sheets.first {
                    return titleOf(firstSheet) ?? "open"
                }
                // Chrome explicitly returned zero open sheets; skip expensive child/grandchild walk.
                continue
            }
            var childrenObj: AnyObject?
            guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement] else {
                continue
            }
            for child in children.prefix(40) {
                if roleOf(child) == kAXSheetRole {
                    return titleOf(child) ?? "open"
                }
                var grandObj: AnyObject?
                if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &grandObj) == .success,
                   let grandchildren = grandObj as? [AXUIElement] {
                    for g in grandchildren.prefix(40) where roleOf(g) == kAXSheetRole {
                        return titleOf(g) ?? "open"
                    }
                }
            }
        }
        return nil
    }

    public static func atomicJSScript() -> String {
        let badList = chromeSensitiveAppleScriptList()
        return """
        on run argv
            set jsCode to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                set t to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        try
                            set t to tab id tIdStr of w
                            set targetWin to w
                            set foundTab to true
                            exit repeat
                        end try
                    end repeat
                    if not foundTab then
                        repeat with w in windows
                            repeat with tItem in tabs of w
                                if ((id of tItem) as text) = tIdStr then
                                    set targetWin to w
                                    set t to tItem
                                    set foundTab to true
                                    exit repeat
                                end if
                            end repeat
                            if foundTab then exit repeat
                        end repeat
                    end if
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set t to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set t to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of t) as text
                set u to URL of t
                set rawTtl to title of t
                set us to character id 31
                set AppleScript's text item delimiters to us
                set ttlParts to text items of rawTtl
                set AppleScript's text item delimiters to " "
                set ttl to ttlParts as text
                set AppleScript's text item delimiters to ""
                if expNeedle is not "" then
                    ignoring case
                        if u does not contain expNeedle then
                            return "EXPECTED_URL_MISMATCH" & us & u & us & expNeedle & us & ttl
                        end if
                    end ignoring
                end if
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & u & us & "NON_HTTP_SCHEME" & us & ttl
                    end if
                    repeat with badPat in \(badList)
                        if (u contains badPat) or (ttl contains badPat) then
                            set isPubExempt to false
                            if badPat = "1password" then
                                if ((u starts with "https://www.1password.com/") or (u starts with "https://support.1password.com/") or (u starts with "https://blog.1password.com/") or (u starts with "https://developer.1password.com/") or (u starts with "https://releases.1password.com/") or (u starts with "https://status.1password.com/")) and (not (u contains "/vault")) and (not (u contains "/passwords")) and (not (ttl contains "vault")) then
                                    set isPubExempt to true
                                end if
                            else if badPat = "bitwarden" then
                                if ((u starts with "https://www.bitwarden.com/") or (u starts with "https://bitwarden.com/") or (u starts with "https://support.bitwarden.com/") or (u starts with "https://blog.bitwarden.com/") or (u starts with "https://docs.bitwarden.com/")) and (not (u contains "/vault")) and (not (u contains "/passwords")) and (not (ttl contains "vault")) then
                                    set isPubExempt to true
                                end if
                            end if
                            if not isPubExempt then
                                return "PRECHECK_SENSITIVE" & us & u & us & badPat & us & ttl
                            end if
                        end if
                    end repeat
                end ignoring
                set reFound to false
                try
                    set t to tab id matchedTabId of targetWin
                    set reFound to true
                end try
                if not reFound then
                    repeat with w in windows
                        try
                            set t to tab id matchedTabId of w
                            set reFound to true
                            exit repeat
                        end try
                    end repeat
                end if
                if not reFound then
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = matchedTabId then
                                set t to tItem
                                set reFound to true
                                exit repeat
                            end if
                        end repeat
                        if reFound then exit repeat
                    end repeat
                end if
                if not reFound then error "Chrome tab vanished before JS execution."
                set jsOut to execute t javascript jsCode
                if jsOut is missing value then set jsOut to ""
                return "OK" & us & matchedWinId & us & matchedTabId & us & u & us & ttl & us & jsOut
            end tell
        end run
        """
    }

    /// Atomically checks target tab scheme & safety INSIDE the same Apple Event that executes JS,
    /// closing any two-process TOCTOU window between inspect and execute.
    private func executeAtomicJS(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> (title: String, url: String, payload: String, chromeWindowId: Int?, tabId: Int?) {
        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let tId = max(0, tabId ?? 0)
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Direct C Mach-port Apple Event fast path (~15-31ms vs ~240ms OSAKit) when tab_id + win_id are cached.
        if tId > 0, let winId = cachedWindowId(forTabId: tId), let pid = resolveDirectChromePid() {
            let t0 = CFAbsoluteTimeGetCurrent()
            var urlPtr: UnsafeMutablePointer<CChar>?
            var status: Int32 = 0
            let infoRC = tandem_ae_chrome_get_tab_info(pid, Int64(winId), Int64(tId), 4000, &urlPtr, nil, &status)
            let url = urlPtr.map { String(cString: $0) } ?? ""
            let title = ""
            if let urlPtr { tandem_fast_free(urlPtr) }
            if infoRC == 0 {
                if !expNeedle.isEmpty && !url.lowercased().contains(expNeedle.lowercased()) {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(expNeedle)'.")
                }
                do {
                    try enforceTabSafety(title: "", url: url)
                } catch {
                    addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    setLastAppleScriptBackend("direct_ae")
                    throw error
                }
                var outPtr: UnsafeMutablePointer<CChar>?
                var execStatus: Int32 = 0
                let execRC = js.withCString { jsPtr in
                    tandem_ae_chrome_exec_js(pid, Int64(winId), Int64(tId), jsPtr, 5000, &outPtr, &execStatus)
                }
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                if execRC == 0 {
                    let payload = outPtr.map { String(cString: $0) } ?? ""
                    if let outPtr { tandem_fast_free(outPtr) }
                    setLastAppleScriptBackend("direct_ae")
                    return (title, url, payload, winId, tId)
                }
                if let outPtr { tandem_fast_free(outPtr) }
                if !ChromeBridge.shouldFallbackDirectAEExec(osStatus: execStatus) {
                    setLastAppleScriptBackend("direct_ae")
                    throw CUError(
                        .actionFailed,
                        "Chrome JS execution timed out after 5s (direct_ae errAETimeout -1712; side-effect status uncertain — not re-running via AppleScript to avoid duplicate side effects).",
                        details: ["dispatch_status": "uncertain", "osstatus": Int(execStatus), "backend": "direct_ae"]
                    )
                }
                invalidateTabWindow(tabId: tId)
            } else {
                addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                invalidateTabWindow(tabId: tId)
            }
        }

        let res = try runAppleScript(
            ChromeBridge.atomicJSScript(),
            args: [js, String(wIdx), String(tIdx), String(tId), expNeedle],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let rawOut = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let usChar = Character(UnicodeScalar(31))
        let isOK = rawOut.hasPrefix("OK\(usChar)")
        let parts = rawOut
            .split(separator: usChar, maxSplits: isOK ? 5 : 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= (isOK ? 6 : 4) else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let resolvedWinId = isOK ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil
        let resolvedTabId = isOK ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil
        if let rw = resolvedWinId, let rt = resolvedTabId {
            cacheTabWindow(tabId: rt, chromeWindowId: rw)
        }
        let chromeWinId = resolvedWinId
        let url = isOK ? parts[3] : parts[1]
        let title = isOK ? parts[4] : parts[3]
        let payload = isOK ? parts[5] : parts[2]

        if status == "EXPECTED_URL_MISMATCH" {
            throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(payload)'.")
        }
        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before JS execution.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload, chromeWinId, resolvedTabId)
    }

    private func mapAppleScriptError(_ stderr: String) -> CUError {
        let lower = stderr.lowercased()
        if lower.contains("expected_url_mismatch") {
            return CUError(.outOfScope, "Resolved Chrome tab URL did not match expected_url_contains.")
        }
        if lower.contains("turned off") || lower.contains("allow javascript from apple events") {
            return CUError(
                .needsPermission,
                "Chrome 'Allow JavaScript from Apple Events' is disabled. Enable View -> Developer -> Allow JavaScript from Apple Events in Google Chrome (setting persists across restarts)."
            )
        }
        if lower.contains("not authorized") || lower.contains("-1743") {
            return CUError(
                .needsPermission,
                "macOS Automation permission for Google Chrome is denied. Allow Terminal/Antigravity under System Settings -> Privacy & Security -> Automation -> Google Chrome."
            )
        }
        if lower.contains("no_chrome_tab") {
            return CUError(.outOfScope, "Chrome tab_index or tab_id did not match an open tab.")
        }
        if lower.contains("no_chrome_window") {
            return CUError(.outOfScope, "No open Google Chrome windows found.")
        }
        let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return CUError(.actionFailed, msg.isEmpty ? "Chrome Apple Events call failed." : msg)
    }

    /// Fetch tab descriptors from a local Chrome remote debugging port (if launched with --remote-debugging-port).
    public func fetchCDPTabs(port: Int = 9222, timeoutSec: Double = 1.5) -> [[String: Any]]? {
        guard let res = cdpClient.listTargets(port: port, timeoutSec: timeoutSec) else {
            return nil
        }
        var tabs: [[String: Any]] = []
        for item in res {
            let title = item.title.replacingOccurrences(of: "\n", with: " ")
            let restricted = ChromeBridge.isRestrictedOrSensitiveTab(title: title, url: item.url)
            tabs.append([
                "cdp_id": item.id,
                "url": restricted ? "<RESTRICTED>" : item.url,
                "title": restricted ? "<REDACTED>" : title,
                "restricted": restricted
            ])
        }
        return tabs
    }

    /// Passive CDP console error ring buffer for a tab matched uniquely via loopback CDP.
    public func consoleErrors(
        urlContains: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) -> [String: Any] {
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "console_errors",
                "cdp_required": true,
                "errors": [] as [[String: Any]],
                "hint": "Launch Chrome with --remote-debugging-port=\(port) to enable passive CDP console/network error capture."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 && tabId == nil && windowIndex == nil && tabIndex == nil {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "console_errors",
                "cdp_required": false,
                "ambiguous": true,
                "errors": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP console read."
            ]
        }
        let errs = cdpClient.consoleErrors(for: resolved)
        return [
            "ok": true,
            "action": "console_errors",
            "backend": "cdp",
            "url": resolved.url,
            "count": errs.count,
            "errors": errs
        ]
    }

    /// Passive CDP HTTP >= 400 / failed load ring buffer for a tab matched uniquely via loopback CDP.
    public func networkErrors(
        urlContains: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) -> [String: Any] {
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "network_errors",
                "cdp_required": true,
                "errors": [] as [[String: Any]],
                "hint": "Launch Chrome with --remote-debugging-port=\(port) to enable passive CDP console/network error capture."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 && tabId == nil && windowIndex == nil && tabIndex == nil {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "network_errors",
                "cdp_required": false,
                "ambiguous": true,
                "errors": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP network read."
            ]
        }
        let errs = cdpClient.networkErrors(for: resolved)
        return [
            "ok": true,
            "action": "network_errors",
            "backend": "cdp",
            "url": resolved.url,
            "count": errs.count,
            "errors": errs
        ]
    }

    public func networkResponses(
        urlContains: String? = nil,
        filterURL: String? = nil,
        sinceActionSeq: Int? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) -> [String: Any] {
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "network_responses",
                "cdp_required": true,
                "responses": [] as [[String: Any]],
                "hint": "Launch Chrome with --remote-debugging-port=\(port) or use action:'headless_scrape' for passive CDP network capture."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "network_responses",
                "cdp_required": false,
                "ambiguous": true,
                "responses": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP network read."
            ]
        }
        let resps = cdpClient.recentNetworkResponses(for: resolved, urlContains: filterURL, sinceActionSeq: sinceActionSeq)
        var result: [String: Any] = [
            "ok": true,
            "action": "network_responses",
            "backend": cdpClient.lastWSBackend,
            "url": resolved.url,
            "current_action_seq": cdpClient.currentActionSeq(),
            "count": resps.count,
            "responses": resps
        ]
        if let sinceActionSeq { result["since_action_seq"] = sinceActionSeq }
        return result
    }

    /// Inspect a downloaded local file using magic bytes, SHA-256 receipt, and HTML-interstitial quarantine.
    public static func inspectDownloadedFile(path rawPath: String, expectedFormat: String? = nil) throws -> [String: Any] {
        let expanded = (rawPath as NSString).expandingTildeInPath
        if let reason = SecurityPolicy.isSensitiveFilePath(expanded) {
            throw CUError(.needsHuman, "Refusing to inspect sensitive local path '\(SafeFileSink.sanitizePathForError(expanded))': \(reason)")
        }
        let validatedPath = try SafeFileSink.validateReadPath(expanded)
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: validatedPath))
        defer { try? fh.close() }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: validatedPath)) ?? [:]
        let totalBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0

        let headData = (try? fh.read(upToCount: 65_536)) ?? Data()
        var hasher = SHA256()
        hasher.update(data: headData)
        var hashedBytes = headData.count
        var shaPartial = false
        let hashLimit = ChromeBridge.maxUploadBytes
        while hashedBytes < hashLimit {
            let chunk = (try? fh.read(upToCount: min(65_536, hashLimit - hashedBytes))) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            hashedBytes += chunk.count
        }
        if hashedBytes < totalBytes {
            shaPartial = true
        }
        let shaHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        let ext = URL(fileURLWithPath: validatedPath).pathExtension.lowercased()
        let bytes = [UInt8](headData)
        var headStr = String(decoding: headData, as: UTF8.self)
        if headStr.hasPrefix("\u{FEFF}") {
            headStr.removeFirst()
        }
        var sniffLower = headStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while sniffLower.hasPrefix("<!--") {
            guard let endRange = sniffLower.range(of: "-->") else { break }
            sniffLower = String(sniffLower[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let trimmedLower = sniffLower

        let detected: String = {
            if bytes.count >= 5 && bytes[0] == 0x25 && bytes[1] == 0x50 && bytes[2] == 0x44 && bytes[3] == 0x46 && bytes[4] == 0x2D {
                return "pdf"
            }
            if bytes.count >= 4 && bytes[0] == 0x50 && bytes[1] == 0x4B && bytes[2] == 0x03 && bytes[3] == 0x04 {
                if ext == "xlsx" || ext == "docx" { return ext }
                return "zip"
            }
            if bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B {
                return "gzip"
            }
            if bytes.count >= 8 && Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
                return "png"
            }
            if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
                return "jpeg"
            }
            if bytes.count >= 4 && bytes[0] == 0x50 && bytes[1] == 0x41 && bytes[2] == 0x52 && bytes[3] == 0x31 {
                return "parquet"
            }
            if trimmedLower.hasPrefix("<!doctype html") || trimmedLower.hasPrefix("<html") || trimmedLower.hasPrefix("<head") || trimmedLower.hasPrefix("<body") ||
               trimmedLower.hasPrefix("<script") || trimmedLower.hasPrefix("<meta ") ||
               (trimmedLower.contains("<form") && trimmedLower.contains("<input")) {
                return "html"
            }
            if (trimmedLower.hasPrefix("{") || trimmedLower.hasPrefix("[")) && totalBytes <= 2_097_152 {
                let fullData = (try? Data(contentsOf: URL(fileURLWithPath: validatedPath))) ?? headData
                if (try? JSONSerialization.jsonObject(with: fullData, options: [])) != nil {
                    return "json"
                }
            } else if trimmedLower.hasPrefix("{") || trimmedLower.hasPrefix("[") {
                return "json"
            }
            if !bytes.contains(0x00) {
                if let firstLine = headStr.components(separatedBy: .newlines).first, firstLine.contains(",") {
                    return "csv"
                }
                return "text"
            }
            return "binary"
        }()

        let normExpectedRaw = (expectedFormat?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            .flatMap { $0.isEmpty ? nil : $0 } ?? ext
        let normExpected: String = {
            switch normExpectedRaw {
            case "jpg": return "jpeg"
            case "gz": return "gzip"
            default: return normExpectedRaw
            }
        }()

        let nonHTMLFormats: Set<String> = ["csv", "tsv", "json", "jsonl", "pdf", "xlsx", "xls", "docx", "zip", "gzip", "parquet", "png", "jpeg", "webp", "xml"]
        let magicBinaryFormats: Set<String> = ["pdf", "png", "jpeg", "zip", "xlsx", "docx", "gzip", "parquet"]

        var formatMismatch = false
        var quarantined = false
        var quarantineReason: String?
        var pageStatus: String?
        var pageStatusSignals: [String]?

        if detected == "html" && nonHTMLFormats.contains(normExpected) {
            let cls = ChromeBridge.classifyHTMLPageStatus(headStr)
            formatMismatch = true
            quarantined = true
            quarantineReason = "html_interstitial_in_\(normExpected)"
            pageStatus = cls.status
            pageStatusSignals = cls.signals
        } else if magicBinaryFormats.contains(normExpected) && detected != normExpected && !(normExpected == "zip" && (detected == "xlsx" || detected == "docx")) {
            formatMismatch = true
            quarantined = true
            quarantineReason = "magic_bytes_mismatch_\(detected)_for_\(normExpected)"
        }

        var receipt: [String: Any] = [
            "ok": true,
            "action": "downloads",
            "path": SafeFileSink.sanitizePathForError(validatedPath),
            "bytes": totalBytes,
            "sha256": shaHex,
            "detected_format": detected,
            "expected_format": normExpected,
            "format_mismatch": formatMismatch,
            "quarantined": quarantined
        ]
        if shaPartial { receipt["sha256_partial"] = true }
        if let quarantineReason { receipt["quarantine_reason"] = quarantineReason }
        if let pageStatus { receipt["page_status"] = pageStatus }
        if let pageStatusSignals, !pageStatusSignals.isEmpty { receipt["page_status_signals"] = pageStatusSignals }
        return receipt
    }

    public func downloads(
        path: String? = nil,
        expectedFormat: String? = nil,
        enable: Bool? = nil,
        urlContains: String? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) throws -> [String: Any] {
        if let p = path?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return try ChromeBridge.inspectDownloadedFile(path: p, expectedFormat: expectedFormat)
        }
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "downloads",
                "cdp_required": true,
                "downloads": [] as [[String: Any]],
                "hint": "Pass path: to inspect any downloaded file offline, or launch Chrome with --remote-debugging-port=\(port) for live CDP download events."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "downloads",
                "cdp_required": false,
                "ambiguous": true,
                "downloads": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab, or path: to inspect a downloaded file."
            ]
        }
        if enable == true {
            StoragePaths.ensureDirectories()
            let res = cdpClient.enableDownloadBehavior(target: resolved, downloadDir: StoragePaths.downloadsDir)
            return [
                "ok": res.ok,
                "action": "downloads",
                "backend": cdpClient.lastWSBackend,
                "enabled": res.ok,
                "download_dir": StoragePaths.downloadsDir,
                "message": res.errorMessage ?? "CDP download tracking enabled."
            ]
        }
        let items = cdpClient.recentDownloads(for: resolved)
        return [
            "ok": true,
            "action": "downloads",
            "backend": cdpClient.lastWSBackend,
            "url": resolved.url,
            "count": items.count,
            "downloads": items
        ]
    }

    public static func formatNetworkBodyResponse(
        rawBody: String,
        base64Encoded: Bool,
        url: String,
        requestId: String,
        backend: String,
        maxBytes: Int? = nil,
        strictLimit: Bool = false
    ) -> [String: Any] {
        if let maxBytes, maxBytes <= 0 {
            return [
                "ok": false,
                "action": "network_body",
                "backend": backend,
                "error_code": CUErrorCode.invalidParams.rawValue,
                "message": "network_body max_bytes must be > 0 (got \(maxBytes))."
            ]
        }
        let defaultCap = ChromeBridge.defaultMaxResponseBytes
        let hardCeiling = maxBytes.map { min($0, defaultCap) } ?? defaultCap
        if rawBody.utf8.count > defaultCap || (strictLimit && rawBody.utf8.count > hardCeiling) {
            let cap = strictLimit ? hardCeiling : defaultCap
            return [
                "ok": false,
                "action": "network_body",
                "backend": backend,
                "error_code": CUErrorCode.responseTooLarge.rawValue,
                "message": "network_body payload exceeded \(cap)-byte cap (\(rawBody.utf8.count) bytes).",
                "details": [
                    "source": "network_body",
                    "max_bytes": cap,
                    "actual_bytes": rawBody.utf8.count
                ]
            ]
        }
        let truncated = rawBody.utf8.count > hardCeiling
        let bodyOut: String = {
            guard truncated else { return rawBody }
            var end = rawBody.startIndex
            var bytes = 0
            while end < rawBody.endIndex {
                let next = rawBody.index(after: end)
                let step = rawBody[end..<next].utf8.count
                if bytes + step > hardCeiling { break }
                bytes += step
                end = next
            }
            return String(rawBody[..<end])
        }()
        return [
            "ok": true,
            "action": "network_body",
            "backend": backend,
            "url": url,
            "request_id": requestId,
            "base64_encoded": base64Encoded,
            "truncated": truncated,
            "body_bytes": rawBody.utf8.count,
            "body": bodyOut
        ]
    }

    public func networkBody(
        requestId: String,
        urlContains: String? = nil,
        port: Int = ChromeCDPClient.defaultPort,
        maxBytes: Int? = nil,
        strictLimit: Bool = false
    ) -> [String: Any] {
        guard !requestId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [
                "ok": false,
                "error_code": CUErrorCode.invalidParams.rawValue,
                "message": "cu_chrome(action:'network_body') requires non-empty request_id."
            ]
        }
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": false,
                "action": "network_body",
                "cdp_required": true,
                "error_code": CUErrorCode.outOfScope.rawValue,
                "message": "CDP endpoint on port \(port) is unreachable."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": false,
                "action": "network_body",
                "ambiguous": true,
                "error_code": CUErrorCode.outOfScope.rawValue,
                "message": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP response body read."
            ]
        }
        let res = cdpClient.getResponseBody(target: resolved, requestId: requestId)
        guard res.ok else {
            return [
                "ok": false,
                "action": "network_body",
                "backend": cdpClient.lastWSBackend,
                "error_code": CUErrorCode.actionFailed.rawValue,
                "message": res.errorMessage ?? "Failed to read CDP response body."
            ]
        }
        let rawBody = res.body ?? ""
        return ChromeBridge.formatNetworkBodyResponse(
            rawBody: rawBody,
            base64Encoded: res.base64Encoded,
            url: resolved.url,
            requestId: requestId,
            backend: cdpClient.lastWSBackend,
            maxBytes: maxBytes,
            strictLimit: strictLimit
        )
    }

    public func headlessScrape(
        url: String,
        js: String? = nil,
        captureNetwork: Bool = true,
        structured: Bool = false,
        waitMs: Int = 4000,
        port: Int = 9223
    ) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }
        let trimmedJS = js?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedJS.isEmpty {
            if case .failure(let err) = ChromeBridge.validateJavaScript(trimmedJS) {
                throw err
            }
        }
        guard let acquired = acquireHeadlessScrapeWorker(port: port) else {
            throw CUError(.actionFailed, "Failed to start isolated --headless=new Chrome worker on loopback port \(port).")
        }
        let activePort = acquired.port
        defer {
            releaseHeadlessScrapeWorker(acquired.worker, isExtra: acquired.isExtra)
        }
        guard let target = cdpClient.createTarget(url: "about:blank", port: activePort, timeoutSec: 3.0) else {
            throw CUError(.actionFailed, "Failed to open scratch tab on isolated headless Chrome worker (port \(activePort)).")
        }
        defer {
            cdpClient.disconnect(targetId: target.id)
            _ = cdpClient.closeTarget(targetId: target.id, port: activePort, timeoutSec: 2.0)
        }
        // Enable passive Runtime/Network capture before navigating so XHR/fetch JSON APIs are captured.
        _ = cdpClient.recentNetworkResponses(for: target)
        _ = cdpClient.navigate(target: target, url: url, timeoutSec: 8.0)

        let boundedMs = max(500, min(30_000, waitMs))
        let deadline = Date().addingTimeInterval(Double(boundedMs) / 1000.0)
        var finalURL = url
        var finalTitle = ""
        var sawReady = false
        while Date() < deadline {
            let chk = cdpClient.evaluate(target: target, expression: "JSON.stringify({ready:document.readyState,url:location.href,title:document.title,bodyLen:(document.body?.innerText||'').trim().length,links:document.querySelectorAll('a').length})", timeoutSec: 2.0)
            if chk.ok, let str = chk.value as? String, let data = str.data(using: .utf8), let obj = JSONCodec.parseObject(data) {
                finalURL = (obj["url"] as? String) ?? finalURL
                finalTitle = (obj["title"] as? String) ?? finalTitle
                let rdy = (obj["ready"] as? String) == "complete"
                let isHTTP = finalURL.lowercased().hasPrefix("http://") || finalURL.lowercased().hasPrefix("https://")
                let bodyLen = (obj["bodyLen"] as? NSNumber)?.intValue ?? 0
                let links = (obj["links"] as? NSNumber)?.intValue ?? 0
                if rdy && isHTTP {
                    sawReady = true
                    if bodyLen >= 200 || links >= 3 {
                        break
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.06)
        }
        if sawReady {
            Thread.sleep(forTimeInterval: 0.35)
        }
        _ = cdpClient.waitForNetworkIdle(target: target, idleMs: 300.0, timeoutMs: min(2500.0, Double(boundedMs)))
        try enforceTabSafety(title: finalTitle, url: finalURL)

        let expr = trimmedJS.isEmpty ? ChromeBridge.extractPageScript(clean: true, structured: structured) : ChromeBridge.evalWrapperJS(trimmedJS)
        let evalRes = cdpClient.evaluate(target: target, expression: expr, timeoutSec: 6.0)
        let transportMs = cdpClient.lastTransportMs
        let backend = cdpClient.lastWSBackend
        guard evalRes.ok else {
            throw CUError(.actionFailed, "headless_scrape evaluation failed: \(evalRes.errorMessage ?? "unknown error")")
        }
        let parsedResult: Any = {
            guard let s = evalRes.value as? String, let data = s.data(using: .utf8),
                  let obj = JSONCodec.parseObject(data) else {
                return evalRes.value ?? NSNull()
            }
            // Unwrap evalWrapperJS envelope ({ ok, dom_hash, result }) when running caller JS
            if !trimmedJS.isEmpty, obj["dom_hash"] != nil, let inner = obj["result"] {
                if let innerStr = inner as? String, let innerData = innerStr.data(using: .utf8),
                   let innerObj = JSONCodec.parseObject(innerData) {
                    return innerObj
                }
                return inner
            }
            return obj
        }()
        let netResps: [[String: Any]] = captureNetwork ? Array(cdpClient.recentNetworkResponses(for: target).suffix(40)) : []
        return [
            "ok": true,
            "action": "headless_scrape",
            "backend": backend,
            "cdp_port": activePort,
            "url": finalURL,
            "title": finalTitle,
            "result": parsedResult,
            "network_responses": netResps,
            "network_response_count": netResps.count,
            "cdp_transport_ms": (transportMs * 1000.0).rounded() / 1000.0
        ]
    }

    private func activateCDPTab(id: String, port: Int = 9222, timeoutSec: Double = 1.5) -> Bool {
        guard ChromeBridge.isValidCDPTargetId(id),
              let url = URL(string: "http://127.0.0.1:\(port)/json/activate/\(id)"),
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return false
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSec
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.dataTask(with: url) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.5)
        return ok
    }

    private func runAppleScript(_ script: String, args: [String] = [], timeoutSec: Double = 5.0) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let mode = (TandemEnv.get("TANDEM_OSA_MODE", legacy: "AGY_CU_OSA_MODE") ?? "inproc").lowercased()
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { addOsaExecMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) }
        if mode != "subprocess",
           let workerResult = osaWorker.execute(script, args: args, timeoutSec: timeoutSec) {
            setLastAppleScriptBackend("osa_worker")
            return (workerResult.stdout, workerResult.stderr, workerResult.exitCode)
        }
        setLastAppleScriptBackend("osascript")
        return try runOsascriptSubprocess(script, args: args, timeoutSec: timeoutSec)
    }

    private func runOsascriptSubprocess(_ script: String, args: [String] = [], timeoutSec: Double = 5.0) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-"] + args

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        defer {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        let dataLock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()
        let ioGroup = DispatchGroup()

        try proc.run()

        if let data = script.data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
        try? stdinPipe.fileHandleForWriting.close()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let chunk = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            stdoutData = chunk
            dataLock.unlock()
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let chunk = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            stderrData = chunk
            dataLock.unlock()
            ioGroup.leave()
        }

        if doneSem.wait(timeout: .now() + timeoutSec) == .timedOut {
            proc.terminate()
            if doneSem.wait(timeout: .now() + 0.2) == .timedOut {
                Darwin.kill(proc.processIdentifier, SIGKILL)
                _ = doneSem.wait(timeout: .now() + 0.3)
            }
            let ioDone = ioGroup.wait(timeout: .now() + 0.3) == .success
            if !ioDone {
                return ("", "osascript timed out after \(timeoutSec)s (terminated; side-effect status unknown)", -1)
            }
            dataLock.lock()
            let errText = String(data: stderrData, encoding: .utf8) ?? ""
            dataLock.unlock()
            return ("", "osascript timed out after \(timeoutSec)s (\(errText))", -1)
        }

        let ioOk = ioGroup.wait(timeout: .now() + 1.0) == .success
        dataLock.lock()
        let outStr = ioOk ? (String(data: stdoutData, encoding: .utf8) ?? "") : ""
        let errStr = ioOk ? (String(data: stderrData, encoding: .utf8) ?? "") : ""
        dataLock.unlock()
        return (outStr, errStr, proc.terminationStatus)
    }
}

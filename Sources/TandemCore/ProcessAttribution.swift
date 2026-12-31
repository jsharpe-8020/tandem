import AppKit
import Darwin
import Foundation

/// One process entry discovered while walking parent PIDs via `proc_pidinfo`.
public struct AncestorInfo: Equatable, Sendable {
    public let pid: pid_t
    public let name: String
    public let path: String

    public init(pid: pid_t, name: String, path: String) {
        self.pid = pid
        self.name = name
        self.path = path
    }
}

/// Identified calling agent harness and GUI host app (for TCC attribution, lease labels, and telemetry).
public struct HostAttribution: Equatable, Sendable {
    public let clientName: String
    public let clientDisplay: String
    public let hostAppName: String?
    public let hostBundleId: String?
    public let hostPid: pid_t?
    public let ownerLabel: String

    public init(
        clientName: String,
        clientDisplay: String,
        hostAppName: String?,
        hostBundleId: String?,
        hostPid: pid_t?,
        ownerLabel: String
    ) {
        self.clientName = clientName
        self.clientDisplay = clientDisplay
        self.hostAppName = hostAppName
        self.hostBundleId = hostBundleId
        self.hostPid = hostPid
        self.ownerLabel = ownerLabel
    }

    public func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "client_name": clientName,
            "client_display": clientDisplay,
            "owner_label": ownerLabel
        ]
        if let hostAppName { dict["host_app_name"] = hostAppName }
        if let hostBundleId { dict["host_bundle_id"] = hostBundleId }
        if let hostPid { dict["host_pid"] = Int(hostPid) }
        return dict
    }
}

/// Walks macOS process ancestry using `proc_pidinfo` / `proc_pidpath` to attribute
/// MCP sessions, Unix-socket daemon peers, TCC inheritance, and telemetry events.
public enum ProcessAttribution {
    public static let maxDepth = 8
    private static let localPeerPidOption: Int32 = 0x002 // LOCAL_PEERPID on Darwin

    private static let harnessMatchers: [(needles: [String], slug: String, display: String)] = [
        (["antigravity", "agy", "agy-cli"], "antigravity", "Antigravity"),
        (["claude"], "claude", "Claude Code"),
        (["cursor"], "cursor", "Cursor"),
        (["codex"], "codex", "Codex"),
        (["gemini"], "gemini", "Gemini CLI"),
        (["windsurf"], "windsurf", "Windsurf"),
        (["zed"], "zed", "Zed"),
        (["qwen"], "qwen", "Qwen Code"),
        (["copilot"], "copilot", "GitHub Copilot CLI"),
        (["hermes"], "hermes", "Hermes Agent"),
        (["cline"], "cline", "Cline"),
        (["visual studio code", "code helper", "vscode", "code"], "vscode", "VS Code")
    ]

    private static let knownHostApps: [String] = [
        "antigravity", "cursor", "visual studio code", "windsurf", "zed",
        "rex", "ghostty", "terminal", "iterm2", "iterm", "warp", "wezterm",
        "alacritty", "kitty", "orca", "xcode"
    ]

    public static func current() -> HostAttribution {
        let leaf = getpid()
        let chain = ancestorChain(startingFrom: leaf, maxDepth: maxDepth)
        return classifyWithLiveBundles(chain: chain, leafPid: leaf)
    }

    public static func forPid(_ startPid: pid_t) -> HostAttribution? {
        guard startPid > 1 else { return nil }
        let chain = ancestorChain(startingFrom: startPid, maxDepth: maxDepth, includeStart: true)
        guard !chain.isEmpty else { return nil }
        return classifyWithLiveBundles(chain: chain, leafPid: startPid)
    }

    /// Resolve the peer process connected to an `AF_UNIX` stream socket via `LOCAL_PEERPID`.
    public static func forPeerSocket(fd: Int32) -> HostAttribution? {
        var peerPid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        let rc = Darwin.getsockopt(fd, SOL_LOCAL, localPeerPidOption, &peerPid, &len)
        guard rc == 0, peerPid > 1 else { return nil }
        return forPid(peerPid)
    }

    /// Walk up parent PIDs starting at `startingFrom` (stopping at PID <= 1 or cycles).
    public static func ancestorChain(
        startingFrom startPid: pid_t,
        maxDepth: Int = maxDepth,
        includeStart: Bool = false
    ) -> [AncestorInfo] {
        var out: [AncestorInfo] = []
        var visited = Set<pid_t>()
        var pid: pid_t = includeStart ? startPid : parentPid(of: startPid)
        while pid > 1 && out.count < maxDepth && !visited.contains(pid) {
            visited.insert(pid)
            let path = processPath(of: pid)
            let name = processName(of: pid, fallbackPath: path)
            out.append(AncestorInfo(pid: pid, name: name, path: path))
            pid = parentPid(of: pid)
        }
        return out
    }

    /// Pure classifier used both live and in deterministic unit tests.
    public static func classify(
        chain: [AncestorInfo],
        leafPid: pid_t? = nil,
        bundleResolver: ((pid_t) -> String?)? = nil
    ) -> HostAttribution {
        var matchedSlug = "local"
        var matchedDisplay = "Local"
        var matchedPid: pid_t?

        for entry in chain {
            let lowerName = entry.name.lowercased()
            let lowerPath = entry.path.lowercased()
            if lowerName == "tandem" || lowerName == "agy-cu" {
                continue
            }
            var hit = false
            let appBundleLower = extractAppBundleName(fromPath: entry.path)?.lowercased()
            let pathComponents = lowerPath.split(separator: "/").map(String.init)
            for rule in harnessMatchers {
                if rule.needles.contains(where: { needle in
                    if lowerName == needle { return true }
                    if let app = appBundleLower, app == needle { return true }
                    if needle.contains(" ") {
                        return lowerName.contains(needle) || (appBundleLower?.contains(needle) == true)
                    }
                    // Match only exact path segments or "<needle>.app", never substrings like "gemini-notes" or "organized.app".
                    return pathComponents.contains("\(needle).app")
                }) {
                    matchedSlug = rule.slug
                    matchedDisplay = rule.display
                    matchedPid = entry.pid
                    hit = true
                    break
                }
            }
            if hit { break }
        }

        // Identify the outermost GUI `.app` host (preferring known terminal/IDE hosts over helpers).
        var hostAppName: String?
        var hostPid: pid_t?
        var fallbackAppName: String?
        var fallbackAppPid: pid_t?

        for entry in chain {
            guard let appName = extractAppBundleName(fromPath: entry.path) else { continue }
            let lowerApp = appName.lowercased()
            if lowerApp.contains("helper") { continue }
            if knownHostApps.contains(where: { lowerApp == $0 || lowerApp.contains($0) }) {
                hostAppName = appName
                hostPid = entry.pid
                break
            }
            if fallbackAppName == nil {
                fallbackAppName = appName
                fallbackAppPid = entry.pid
            }
        }
        if hostAppName == nil {
            hostAppName = fallbackAppName
            hostPid = fallbackAppPid
        }

        let resolvedBundleId = hostPid.flatMap { bundleResolver?($0) }
        let displayPid = hostPid ?? matchedPid ?? leafPid

        let ownerLabel: String
        if let app = hostAppName {
            let appMatchesClient = matchedDisplay.lowercased() == app.lowercased()
                || (matchedSlug == "vscode" && app.lowercased().contains("visual studio code"))
            if matchedSlug == "local" {
                if let p = hostPid ?? leafPid {
                    ownerLabel = "\(app) (pid \(p))"
                } else {
                    ownerLabel = app
                }
            } else if appMatchesClient {
                if let p = displayPid {
                    ownerLabel = "\(matchedDisplay) (pid \(p))"
                } else {
                    ownerLabel = matchedDisplay
                }
            } else if let p = displayPid {
                ownerLabel = "\(matchedDisplay) (\(app), pid \(p))"
            } else {
                ownerLabel = "\(matchedDisplay) (\(app))"
            }
        } else if matchedSlug != "local" {
            if let p = matchedPid ?? leafPid {
                ownerLabel = "\(matchedDisplay) (pid \(p))"
            } else {
                ownerLabel = matchedDisplay
            }
        } else if let p = leafPid {
            ownerLabel = "Local (pid \(p))"
        } else {
            ownerLabel = "Local"
        }

        return HostAttribution(
            clientName: matchedSlug,
            clientDisplay: matchedDisplay,
            hostAppName: hostAppName,
            hostBundleId: resolvedBundleId,
            hostPid: hostPid,
            ownerLabel: ownerLabel
        )
    }

    private static func classifyWithLiveBundles(chain: [AncestorInfo], leafPid: pid_t?) -> HostAttribution {
        classify(chain: chain, leafPid: leafPid) { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    }

    static func extractAppBundleName(fromPath path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let parts = path.split(separator: "/")
        for part in parts where part.hasSuffix(".app") {
            let name = String(part.dropLast(4))
            if !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private static func parentPid(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    private static func processPath(of pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return "" }
        return String(cString: buf)
    }

    /// Parses a raw `KERN_PROCARGS2` buffer into its argv vector, preserving empty strings
    /// including `argv[0] == ""` by using XNU's pointer-size alignment boundary after `exec_path`.
    public static func parseProcArgs2(_ buffer: [UInt8]) -> [String]? {
        let headerSize = MemoryLayout<Int32>.size
        guard buffer.count > headerSize else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 65_536 else { return nil }

        var endExec = headerSize
        while endExec < buffer.count && buffer[endExec] != 0 {
            endExec += 1
        }
        guard endExec < buffer.count else { return nil }

        let execLen = endExec - headerSize
        let align = MemoryLayout<Int>.size
        let paddedExecLen = ((execLen / align) + 1) * align
        var idx = headerSize + paddedExecLen
        if idx > buffer.count || buffer[endExec..<idx].contains(where: { $0 != 0 }) {
            // Fallback for non-8-byte alignment: skip NUL padding bytes.
            idx = endExec
            while idx < buffer.count && buffer[idx] == 0 {
                idx += 1
            }
        }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        while idx < buffer.count && args.count < Int(argc) {
            let start = idx
            while idx < buffer.count && buffer[idx] != 0 {
                idx += 1
            }
            if idx > start {
                args.append(String(decoding: buffer[start..<idx], as: UTF8.self))
            } else {
                args.append("")
            }
            idx += 1
        }
        return args.isEmpty ? nil : args
    }

    /// Reads the argv vector of a live process via `sysctl([CTL_KERN, KERN_PROCARGS2, pid])`.
    /// Retries on transient `ENOMEM` growth races and returns `nil` if inaccessible or malformed.
    public static func processArguments(of pid: pid_t) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let maxBytes = 2 * 1024 * 1024
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size,
              size <= maxBytes else {
            return nil
        }

        for attempt in 0..<3 {
            let allocSize = min(maxBytes, max(size, MemoryLayout<Int32>.size + 1))
            var buffer = [UInt8](repeating: 0, count: allocSize)
            var outSize = allocSize
            let rc = buffer.withUnsafeMutableBytes { raw -> Int32 in
                sysctl(&mib, 3, raw.baseAddress, &outSize, nil, 0)
            }
            if rc == 0, outSize > MemoryLayout<Int32>.size {
                let used = min(outSize, buffer.count)
                return parseProcArgs2(Array(buffer[0..<used]))
            }
            if rc == -1 && errno == ENOMEM && attempt < 2 {
                var queried = 0
                if sysctl(&mib, 3, nil, &queried, nil, 0) == 0 && queried > allocSize {
                    size = min(maxBytes, queried)
                } else {
                    size = min(maxBytes, allocSize * 2)
                }
                continue
            }
            return nil
        }
        return nil
    }

    private static func processName(of pid: pid_t, fallbackPath: String) -> String {
        if !fallbackPath.isEmpty {
            let base = (fallbackPath as NSString).lastPathComponent
            if !base.isEmpty { return base }
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return "" }
        return withUnsafeBytes(of: info.pbi_name) { raw in
            let ptr = raw.bindMemory(to: CChar.self).baseAddress!
            return String(cString: ptr)
        }
    }
}

/// Pure dotted-version comparison used by the menu bar updater and unit tests.
public enum TandemSemver {
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        let parse: (String) -> [Int] = { raw in
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") {
                s.removeFirst()
            }
            if let dash = s.firstIndex(of: "-") {
                s = String(s[..<dash])
            }
            if let plus = s.firstIndex(of: "+") {
                s = String(s[..<plus])
            }
            return s.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parse(candidate)
        let b = parse(current)
        let n = max(a.count, b.count)
        for i in 0..<n {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

import CoreGraphics
import Darwin
import Foundation

/// Cross-client lease table allowing parallel daemon clients to own distinct
/// macOS windows or Chrome tabs concurrently without stepping on each other.
public final class ResourceLeaseTable: @unchecked Sendable {
    private let lock = NSLock()
    private var windowLeases: [CGWindowID: String] = [:]
    private var tabLeases: [Int: String] = [:]
    private var clientLabels: [String: String] = [:]

    public init() {}

    public func registerClient(_ clientId: String, label: String) {
        lock.lock()
        clientLabels[clientId] = label
        lock.unlock()
    }

    public func unregisterClient(_ clientId: String) {
        lock.lock()
        clientLabels.removeValue(forKey: clientId)
        lock.unlock()
    }

    private func ownerDescription(for clientId: String) -> String {
        if let label = clientLabels[clientId], !label.isEmpty {
            return "\(label) ('\(clientId)')"
        }
        return "'\(clientId)'"
    }

    public func acquireWindow(_ windowId: CGWindowID, clientId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let owner = windowLeases[windowId], owner != clientId {
            throw CUError(
                .outOfScope,
                "Window \(windowId) is currently leased by \(ownerDescription(for: owner)). Target a different window or release it first."
            )
        }
        windowLeases[windowId] = clientId
    }

    public func releaseWindow(_ windowId: CGWindowID, clientId: String) {
        lock.lock()
        if windowLeases[windowId] == clientId {
            windowLeases.removeValue(forKey: windowId)
        }
        lock.unlock()
    }

    public func acquireTab(_ tabId: Int, clientId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let owner = tabLeases[tabId], owner != clientId {
            throw CUError(
                .outOfScope,
                "Chrome tab \(tabId) is currently leased by \(ownerDescription(for: owner))."
            )
        }
        tabLeases[tabId] = clientId
    }

    public func releaseTab(_ tabId: Int, clientId: String) {
        lock.lock()
        if tabLeases[tabId] == clientId {
            tabLeases.removeValue(forKey: tabId)
        }
        lock.unlock()
    }

    public func releaseAll(clientId: String) {
        lock.lock()
        windowLeases = windowLeases.filter { $0.value != clientId }
        tabLeases = tabLeases.filter { $0.value != clientId }
        lock.unlock()
    }

    @discardableResult
    public func releaseAllClients() -> Int {
        lock.lock()
        let count = windowLeases.count + tabLeases.count
        windowLeases.removeAll()
        tabLeases.removeAll()
        lock.unlock()
        return count
    }

    public func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let windowOwners = Dictionary(uniqueKeysWithValues: windowLeases.map { (String($0.key), clientLabels[$0.value] ?? $0.value) })
        let tabOwners = Dictionary(uniqueKeysWithValues: tabLeases.map { (String($0.key), clientLabels[$0.value] ?? $0.value) })
        return [
            "windows": Dictionary(uniqueKeysWithValues: windowLeases.map { (String($0.key), $0.value) }),
            "tabs": Dictionary(uniqueKeysWithValues: tabLeases.map { (String($0.key), $0.value) }),
            "owners": clientLabels,
            "window_owners": windowOwners,
            "tab_owners": tabOwners
        ]
    }
}

/// Shared warm runtime amortized across all MCP clients connected to `tandem --daemon`.
/// Each client retains its own isolated `CUSession` (`OwnedResources`, `StuckDetector`, scope),
/// while sharing compiled AppleScripts, pooled CDP WebSockets, `PlanCache`, `RecipeStore`, `leases`, and `CaptureEngine`.
public final class SharedRuntime: @unchecked Sendable {
    public let planCache: PlanCache
    public let recipeStore: RecipeStore
    public let osaCache: OSAScriptCache
    public let cdpClient: ChromeCDPClient
    public let captureEngine: CaptureEngine
    public let auditLogger: AuditLogger
    public let leases: ResourceLeaseTable
    public let drivers: DriverRegistry

    public init(
        planCache: PlanCache = PlanCache(filePath: PlanCache.defaultCachePath),
        recipeStore: RecipeStore = RecipeStore(),
        osaCache: OSAScriptCache = OSAScriptCache(),
        cdpClient: ChromeCDPClient = ChromeCDPClient(),
        captureEngine: CaptureEngine = CaptureEngine(),
        auditLogger: AuditLogger = AuditLogger(),
        leases: ResourceLeaseTable = ResourceLeaseTable()
    ) {
        self.planCache = planCache
        self.recipeStore = recipeStore
        self.osaCache = osaCache
        self.cdpClient = cdpClient
        self.captureEngine = captureEngine
        self.auditLogger = auditLogger
        self.leases = leases
        self.drivers = DriverRegistry.makeDefault(osaCache: osaCache, cdpClient: cdpClient)
    }

    public func makeSession(
        clientId: String = String(UUID().uuidString.prefix(8)),
        hostAttribution: HostAttribution? = nil,
        startEventTap: Bool = true
    ) -> CUSession {
        CUSession(sharedRuntime: self, clientId: clientId, hostAttribution: hostAttribution, startEventTap: startEventTap)
    }

    public func shutdown() {
        captureEngine.stopWarmStream()
        cdpClient.disconnectAll()
        osaCache.clear()
    }
}

/// Resident same-UID Unix domain socket daemon serving concurrent MCP clients
/// over newline-delimited JSON-RPC 2.0 with strict `getpeereid` authorization.
public final class DaemonServer: @unchecked Sendable {
    public static var defaultSocketPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/tandem/daemon.sock")
    }

    public let socketPath: String
    public let profile: MCPToolProfile
    public let runtime: SharedRuntime
    public let startEventTapPerSession: Bool

    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var clientFds: Set<Int32> = []
    private var connectedClientCount = 0
    private var startedAt = Date()
    private var acceptThread: Thread?
    private let readySem = DispatchSemaphore(value: 0)
    private var startError: String?

    public init(
        socketPath: String = DaemonServer.defaultSocketPath,
        profile: MCPToolProfile = .full,
        runtime: SharedRuntime = SharedRuntime(),
        startEventTapPerSession: Bool = false
    ) {
        self.socketPath = socketPath
        self.profile = profile
        self.runtime = runtime
        self.startEventTapPerSession = startEventTapPerSession
    }

    deinit {
        stop()
    }

    public func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            var parentStat = stat()
            if Darwin.lstat(parentDir, &parentStat) == 0 && (parentStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked daemon socket directory '\(parentDir)'.")
            }
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentDir, 0o700)
        }

        // Refuse symlinked socket path and probe stale socket before unlinking.
        var existingStat = stat()
        if Darwin.lstat(socketPath, &existingStat) == 0 {
            if (existingStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked daemon socket '\(socketPath)'.")
            }
            if existingStat.st_uid != Darwin.getuid() {
                throw CUError(.actionFailed, "Existing daemon socket '\(socketPath)' is not owned by current user.")
            }
            if Self.canConnect(to: socketPath) {
                throw CUError(.actionFailed, "Another tandem daemon is already listening at '\(socketPath)'.")
            }
            _ = Darwin.unlink(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to create AF_UNIX socket (errno=\(errno)).")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw CUError(.invalidParams, "Daemon socket path exceeds \(maxLen) bytes.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                rawBuf.copyMemory(from: src)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindRc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw CUError(.actionFailed, "Failed to bind daemon socket '\(socketPath)' (errno=\(err)).")
        }
        _ = Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw CUError(.actionFailed, "Failed to listen on daemon socket '\(socketPath)' (errno=\(err)).")
        }

        stateLock.lock()
        self.listenFd = fd
        self.running = true
        self.startedAt = Date()
        stateLock.unlock()

        let t = Thread { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        t.name = "tandem.daemon-accept"
        t.qualityOfService = .userInitiated
        self.acceptThread = t
        t.start()
        _ = readySem.wait(timeout: .now() + 0.5)
    }

    public func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        let lfd = listenFd
        listenFd = -1
        let fds = Array(clientFds)
        clientFds.removeAll()
        stateLock.unlock()

        guard wasRunning || lfd >= 0 else { return }
        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            _ = Darwin.close(lfd)
        }
        for cfd in fds {
            _ = Darwin.shutdown(cfd, SHUT_RDWR)
            _ = Darwin.close(cfd)
        }
        _ = Darwin.unlink(socketPath)
    }

    public func runUntilStopped() {
        while true {
            stateLock.lock()
            let alive = running
            stateLock.unlock()
            if !alive { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func acceptLoop(listenFd: Int32) {
        readySem.signal()
        while true {
            stateLock.lock()
            let alive = running
            stateLock.unlock()
            if !alive { break }

            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let cfd = Darwin.accept(listenFd, &clientAddr, &clientLen)
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            // Strict peer UID verification: reject any connection from another user.
            var euid: uid_t = 0
            var egid: gid_t = 0
            if Darwin.getpeereid(cfd, &euid, &egid) != 0 || euid != Darwin.getuid() {
                Darwin.close(cfd)
                continue
            }

            stateLock.lock()
            if !running {
                stateLock.unlock()
                Darwin.close(cfd)
                break
            }
            clientFds.insert(cfd)
            stateLock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serveClient(fd: cfd)
            }
        }
    }

    private func handleControlCommand(_ action: String, obj: [String: Any]) -> [String: Any] {
        switch action {
        case "status":
            let (uptime, clients): (Double, Int) = stateLock.withLock {
                (max(0, Date().timeIntervalSince(startedAt)), connectedClientCount)
            }
            return [
                "ok": true,
                "version": MCPServer.serverVersion,
                "pid": Int(getpid()),
                "uptime_s": (uptime * 100.0).rounded() / 100.0,
                "connected_clients": clients,
                "leases": runtime.leases.snapshot(),
                "approvals": ExactApprovalStore().listPending().map { $0.toDict() },
                "net_savings": TelemetryStore.computeNetSavings()
            ]
        case "approve":
            guard let id = obj["approval_id"] as? String else {
                return CUError(.invalidParams, "approval_id is required.").toDictionary()
            }
            do {
                let rec = try ExactApprovalStore().approve(id: id)
                return ["ok": true, "approved": rec.toDict()]
            } catch let err as CUError {
                return err.toDictionary()
            } catch {
                return ["ok": false, "error_code": "APPROVAL_INVALID", "message": error.localizedDescription]
            }
        case "deny":
            guard let id = obj["approval_id"] as? String else {
                return CUError(.invalidParams, "approval_id is required.").toDictionary()
            }
            do {
                let rec = try ExactApprovalStore().deny(id: id)
                return ["ok": true, "denied": rec.toDict()]
            } catch let err as CUError {
                return err.toDictionary()
            } catch {
                return ["ok": false, "error_code": "APPROVAL_INVALID", "message": error.localizedDescription]
            }
        case "release_all":
            let released = runtime.leases.releaseAllClients()
            return ["ok": true, "released_count": released]
        default:
            return CUError(.invalidParams, "Unknown tandem_control command '\(action)'.").toDictionary()
        }
    }

    private func serveClient(fd: Int32) {
        let writeLock = NSLock()
        func writeLine(_ line: String) {
            guard let data = (line + "\n").data(using: .utf8) else { return }
            writeLock.lock()
            defer { writeLock.unlock() }
            data.withUnsafeBytes { buf in
                var written = 0
                while written < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }

        // Read first newline-delimited frame BEFORE creating CUSession so control-only
        // connections (menu bar 60s poll, approve/deny, energy ping) never spawn event taps,
        // --grip-helper, journals, or increment connectedClientCount.
        var buffer = Data()
        let maxBufferBytes = 4 * 1024 * 1024
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var firstLine: String?
        while firstLine == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                stateLock.lock()
                clientFds.remove(fd)
                stateLock.unlock()
                _ = Darwin.close(fd)
                return
            }
            if buffer.count + n > maxBufferBytes {
                stateLock.lock()
                clientFds.remove(fd)
                stateLock.unlock()
                _ = Darwin.close(fd)
                return
            }
            buffer.append(contentsOf: chunk[0..<n])
            if let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nlIndex]
                buffer.removeSubrange(buffer.startIndex...nlIndex)
                var str = String(decoding: lineData, as: UTF8.self)
                if str.hasSuffix("\r") { str.removeLast() }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    firstLine = trimmed
                }
            }
        }

        if let fl = firstLine,
           let parsed = JSONCodec.parseObject(Data(fl.utf8)),
           let ctrl = parsed["tandem_control"] as? String {
            let reply = handleControlCommand(ctrl, obj: parsed)
            writeLine(JSONCodec.stringify(reply))
            stateLock.lock()
            clientFds.remove(fd)
            stateLock.unlock()
            _ = Darwin.close(fd)
            return
        }

        let peerAttr = ProcessAttribution.forPeerSocket(fd: fd)
        let clientId = "cli-\(fd)-\(UUID().uuidString.prefix(6))"
        let ownerLabel = peerAttr?.ownerLabel ?? clientId
        let session = runtime.makeSession(clientId: clientId, hostAttribution: peerAttr, startEventTap: startEventTapPerSession)
        let server = MCPServer(session: session, profile: profile)
        let group = DispatchGroup()

        runtime.leases.registerClient(clientId, label: ownerLabel)
        stateLock.withLock { connectedClientCount += 1 }

        defer {
            group.wait()
            session.shutdownCleanup(closeEphemeralTabs: true)
            runtime.leases.releaseAll(clientId: clientId)
            runtime.leases.unregisterClient(clientId)
            stateLock.lock()
            connectedClientCount = max(0, connectedClientCount - 1)
            clientFds.remove(fd)
            stateLock.unlock()
            _ = Darwin.close(fd)
        }

        if let fl = firstLine {
            group.enter()
            Task.detached(priority: .userInitiated) {
                defer { group.leave() }
                if let resp = await server.handleJSONLine(fl) {
                    writeLine(resp)
                }
            }
        }

        while true {
            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nlIndex]
                buffer.removeSubrange(buffer.startIndex...nlIndex)
                var str = String(decoding: lineData, as: UTF8.self)
                if str.hasSuffix("\r") { str.removeLast() }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }

                if let parsed = JSONCodec.parseObject(Data(trimmed.utf8)),
                   let ctrl = parsed["tandem_control"] as? String {
                    let reply = handleControlCommand(ctrl, obj: parsed)
                    writeLine(JSONCodec.stringify(reply))
                    continue
                }

                group.enter()
                Task.detached(priority: .userInitiated) {
                    defer { group.leave() }
                    if let resp = await server.handleJSONLine(trimmed) {
                        writeLine(resp)
                    }
                }
            }

            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            if buffer.count + n > maxBufferBytes { break }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    public static func canConnect(to socketPath: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        guard let rc = try? connectSocket(fd: fd, socketPath: socketPath) else {
            return false
        }
        return rc == 0
    }

    public static func connectSocket(fd: Int32, socketPath: String) throws -> Int32 {
        var st = stat()
        guard Darwin.lstat(socketPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFSOCK,
              st.st_uid == Darwin.getuid() else {
            throw CUError(.actionFailed, "Daemon socket '\(socketPath)' missing, symlinked, or wrong owner.")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw CUError(.invalidParams, "Daemon socket path exceeds \(maxLen) bytes.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                rawBuf.copyMemory(from: src)
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
    }
}

/// Thin stdio <-> Unix-socket relay client for `tandem --connect` (supports `--autostart`).
public enum DaemonClient {
    public static func sendControl(
        _ payload: [String: Any],
        socketPath: String = DaemonServer.defaultSocketPath,
        timeoutSec: Double = 2.0
    ) -> [String: Any]? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        let whole = Int(timeoutSec)
        let frac = Int((timeoutSec - Double(whole)) * 1_000_000.0)
        var tv = timeval(tv_sec: max(0, whole), tv_usec: Int32(max(0, frac)))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let rc = try? DaemonServer.connectSocket(fd: fd, socketPath: socketPath), rc == 0 else {
            return nil
        }
        guard let reqData = (JSONCodec.stringify(payload) + "\n").data(using: .utf8) else {
            return nil
        }
        let sentOK: Bool = reqData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        guard sentOK else { return nil }

        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxBytes = 2 * 1024 * 1024
        while buf.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if let nl = buf.firstIndex(of: 0x0A) {
                let lineData = buf[buf.startIndex..<nl]
                return JSONCodec.parseObject(Data(lineData))
            }
        }
        return JSONCodec.parseObject(buf)
    }

    public static func ensureDaemonRunning(
        socketPath: String = DaemonServer.defaultSocketPath,
        profile: MCPToolProfile = .full,
        executablePath: String = CommandLine.arguments[0],
        timeoutSec: Double = 2.0
    ) throws {
        if DaemonServer.canConnect(to: socketPath) { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["--daemon", "--socket", socketPath, "--profile", profile.rawValue]
        let devNull = FileHandle(forWritingAtPath: "/dev/null")
        proc.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        proc.standardOutput = devNull
        proc.standardError = devNull
        try proc.run()

        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if DaemonServer.canConnect(to: socketPath) {
                return
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw CUError(.actionFailed, "Auto-started tandem daemon did not become reachable at '\(socketPath)' within \(timeoutSec)s.")
    }

    public static func relayStdio(
        socketPath: String = DaemonServer.defaultSocketPath,
        autostart: Bool = false,
        profile: MCPToolProfile = .full
    ) throws {
        if autostart && !DaemonServer.canConnect(to: socketPath) {
            try ensureDaemonRunning(socketPath: socketPath, profile: profile)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to create client AF_UNIX socket.")
        }
        defer { _ = Darwin.close(fd) }
        let rc = try DaemonServer.connectSocket(fd: fd, socketPath: socketPath)
        guard rc == 0 else {
            throw CUError(.actionFailed, "Failed to connect to daemon socket '\(socketPath)' (errno=\(errno)).")
        }

        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                let data = Data(bytes: buf, count: n)
                FileHandle.standardOutput.write(data)
                fflush(stdout)
            }
            readerDone.signal()
        }

        var inBuf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(STDIN_FILENO, &inBuf, inBuf.count)
            if n <= 0 { break }
            var written = 0
            while written < n {
                let w = inBuf.withUnsafeBytes { raw in
                    Darwin.write(fd, raw.baseAddress!.advanced(by: written), n - written)
                }
                if w <= 0 { break }
                written += w
            }
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        _ = readerDone.wait(timeout: .now() + 2.0)
    }
}

import TandemCore
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

private final class StdoutWriter: @unchecked Sendable {
    private let lock = NSLock()

    func writeLine(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        lock.lock()
        FileHandle.standardOutput.write(data)
        fflush(stdout)
        lock.unlock()
    }
}

private func writeStderr(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func flagValue(_ args: [String], name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

@main
struct TandemEntrypoint {
    static func main() {
        let args = CommandLine.arguments
        signal(SIGPIPE, SIG_IGN)

        // Clean main-thread OSAKit worker mode (zero AppKit/HIToolbox initialized).
        if args.contains("--osa-worker") {
            OSAScriptCache.runWorkerLoop()
            exit(0)
        }

        // Out-of-process stuck-key/button crash reaper mode.
        if args.contains("--grip-helper") {
            let tag = flagValue(args, name: "--tag").flatMap(Int64.init) ?? 0x4147_5943_5500_0001
            GripReaperClient.runHelperLoop(syntheticTag: tag)
            exit(0)
        }

        // Out-of-process Tandem Steplight (click-through Target Ring & Warm Paper Step Card) helper.
        if args.contains("--steplight") || args.contains("--guide-hud") {
            GuideHUDRunner.runMainLoop()
            exit(0)
        }

        Task {
            await runAsyncMain(args: args)
        }
        dispatchMain()
    }

    static func runAsyncMain(args: [String]) async {
        let stdoutWriter = StdoutWriter()

        let profile: MCPToolProfile = {
            if let raw = flagValue(args, name: "--profile")?.lowercased(),
               let parsed = MCPToolProfile(rawValue: raw) {
                return parsed
            }
            return MCPToolProfile.fromEnvironment()
        }()
        let socketPath = flagValue(args, name: "--socket") ?? DaemonServer.defaultSocketPath

        // Thin relay mode connecting to an existing resident daemon (with optional --autostart).
        let autoStart = args.contains("--autostart") || (TandemEnv.get("TANDEM_DAEMON", legacy: "AGY_CU_DAEMON")?.lowercased() == "auto")
        if args.contains("--connect") || (TandemEnv.get("TANDEM_DAEMON", legacy: "AGY_CU_DAEMON")?.lowercased() == "auto" && !args.contains("--daemon") && !args.contains("--cli")) {
            do {
                try DaemonClient.relayStdio(socketPath: socketPath, autostart: autoStart, profile: profile)
                exit(0)
            } catch {
                writeStderr("tandem --connect failed: \(error.localizedDescription)")
                exit(1)
            }
        }

        // Resident Unix-socket daemon mode sharing warm runtimes across clients.
        if args.contains("--daemon") {
            let runtime = SharedRuntime()
            let daemon = DaemonServer(socketPath: socketPath, profile: profile, runtime: runtime, startEventTapPerSession: true)
            do {
                try daemon.start()
            } catch {
                writeStderr("tandem --daemon failed: \(error.localizedDescription)")
                exit(1)
            }

            var nodeHub: RemoteNodeHub?
            if let portRaw = flagValue(args, name: "--node-port") {
                guard let portNum = UInt16(portRaw), portNum > 0 else {
                    writeStderr("tandem --node-port requires a valid TCP port (1-65535).")
                    daemon.stop()
                    exit(2)
                }
                guard let token = TandemEnv.get("TANDEM_NODE_TOKEN", legacy: "AGY_CU_NODE_TOKEN"),
                      !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    writeStderr("tandem --node-port requires non-empty TANDEM_NODE_TOKEN (or legacy AGY_CU_NODE_TOKEN).")
                    daemon.stop()
                    exit(1)
                }
                do {
                    let hub = try RemoteNodeHub(port: portNum, authToken: token)
                    try hub.start()
                    nodeHub = hub
                    writeStderr("tandem remote node hub listening on 127.0.0.1:\(hub.boundPort)")
                } catch {
                    writeStderr("tandem --node-port failed: \(error.localizedDescription)")
                    daemon.stop()
                    exit(1)
                }
            }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let stopHandler: () -> Void = {
                nodeHub?.stop()
                daemon.stop()
                runtime.shutdown()
                _exit(0)
            }
            let s1 = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
            s1.setEventHandler(handler: stopHandler); s1.resume()
            let s2 = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
            s2.setEventHandler(handler: stopHandler); s2.resume()
            let s3 = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global(qos: .utility))
            s3.setEventHandler(handler: stopHandler); s3.resume()

            writeStderr("tandem v\(MCPServer.serverVersion) daemon listening on \(socketPath) (profile=\(profile.rawValue))")
            daemon.runUntilStopped()
            nodeHub?.stop()
            runtime.shutdown()
            exit(0)
        }

        // Top-level Pond-style shorthands (`tandem install` / `tandem uninstall`) before starting any event tap.
        if args.count >= 2 && (args[1] == "install" || args[1] == "uninstall") {
            let subArgs = Array(args.dropFirst(2))
            let isUninstall = (args[1] == "uninstall")
            let dryRun = subArgs.contains("--dry-run")
            let asJSON = subArgs.contains("--json")
            let withDaemon = subArgs.contains("--with-daemon")
            let purge = subArgs.contains("--purge")
            let noLaunchd = subArgs.contains("--no-launchd") || (ProcessInfo.processInfo.environment["NO_LAUNCHD"] != nil)
            let homeOverride: String?
            switch TandemInstaller.resolveHomeOverride(args: subArgs) {
            case .failure(let err):
                writeStderr("tandem \(args[1]): \(err.message)")
                exit(2)
            case .success(let val):
                homeOverride = val
            }
            let repoRoot: String? = {
                let cwd = FileManager.default.currentDirectoryPath
                if FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent("Package.swift")) {
                    return cwd
                }
                return nil
            }()
            let installer = homeOverride.map {
                TandemInstaller(homeDir: $0, repoRoot: repoRoot, launchdAllowed: !noLaunchd)
            } ?? TandemInstaller(repoRoot: repoRoot, launchdAllowed: !noLaunchd)
            let report = isUninstall
                ? installer.uninstall(purge: purge, dryRun: dryRun)
                : installer.install(withDaemon: withDaemon, dryRun: dryRun)
            if asJSON {
                stdoutWriter.writeLine(JSONCodec.stringify(report.toDict(), pretty: true))
            } else {
                stdoutWriter.writeLine(report.formatText())
            }
            exit(report.ok ? 0 : 1)
        }

        let isCLI = args.count >= 2 && args[1] == "--cli"
        let session = CUSession(startEventTap: !isCLI)
        defer { session.shutdownCleanup(closeEphemeralTabs: false) }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        sigTermSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigTermSrc.resume()
        let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
        sigIntSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigIntSrc.resume()
        let sigHupSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global(qos: .utility))
        sigHupSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigHupSrc.resume()

        if isCLI {
            let sub = args.count >= 3 ? args[2] : "status"
            switch sub {
            case "status":
                let res = await session.callTool(name: "cu_status", args: [:])
                stdoutWriter.writeLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            case "doctor":
                let host = ProcessAttribution.current()
                let hostDesc = host.hostAppName.map { "\($0) (pid \(host.hostPid ?? getppid()))" } ?? host.ownerLabel
                let axReach = AXEngine.trustReach()
                let axOk = AXIsProcessTrusted()
                let screenOk = CGPreflightScreenCaptureAccess()
                let inputMonOk = CGPreflightListenEventAccess()
                let chromeRunning = !ChromeBridge.runningGUIChromeApps().isEmpty
                let cdpPort = ChromeCDPClient.defaultPort
                let cdpReachable = ChromeCDPClient.isEnabled && ChromeCDPClient().isEndpointReachable(port: cdpPort)
                var fixes: [String] = []
                if !axOk {
                    fixes.append("Enable Accessibility for \(hostDesc): open 'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility'")
                } else if axReach == .some {
                    fixes.append("Accessibility covers some apps only; grant target apps via 'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility'")
                }
                if !screenOk {
                    fixes.append("Enable Screen Recording for \(hostDesc): open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'")
                }
                if !inputMonOk {
                    fixes.append("Enable Input Monitoring for \(hostDesc) (hardware HID abort watchdog): open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent'")
                }
                if !chromeRunning {
                    fixes.append("Launch Google Chrome before using cu_chrome.")
                }
                if chromeRunning && !cdpReachable {
                    fixes.append("Optional: enable View -> Developer -> Allow JavaScript from Apple Events for zero-config cu_chrome, or launch Chrome with --remote-debugging-port=\(cdpPort) for CDP network-idle & WebSocket extras.")
                }
                let report: [String: Any] = [
                    "ok": true,
                    "version": MCPServer.serverVersion,
                    "overall_ready": axOk && screenOk,
                    "host": host.toDict(),
                    "ax": axOk,
                    "ax_reach": axReach.rawValue,
                    "ax_settings_url": "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                    "screen_recording": screenOk,
                    "screen_recording_settings_url": "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                    "input_monitoring": inputMonOk,
                    "input_monitoring_settings_url": "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
                    "chrome_running": chromeRunning,
                    "chrome_cdp_reachable": cdpReachable,
                    "chrome_cdp_port": cdpPort,
                    "fixes": fixes
                ]
                stdoutWriter.writeLine(JSONCodec.stringify(report, pretty: true))
                exit((axOk && screenOk) ? 0 : 1)
            case "apps":
                let res = await session.callTool(name: "cu_apps", args: ["action": "list"])
                stdoutWriter.writeLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            case "reap":
                let dryRun = args.contains("--dry-run")
                let report = SessionJournal.reapOrphanedSessions(dryRun: dryRun)
                stdoutWriter.writeLine(JSONCodec.stringify(report.toDict(), pretty: true))
                exit(0)
            case "replay":
                guard args.count >= 4 else {
                    writeStderr("Usage: tandem --cli replay <path-to-journal.jsonl>")
                    exit(2)
                }
                let fold = SessionJournal.foldJournal(atPath: args[3])
                stdoutWriter.writeLine(JSONCodec.stringify(fold.toDict(), pretty: true))
                exit(0)
            case "export-fault":
                guard args.count >= 4 else {
                    writeStderr("Usage: tandem --cli export-fault <path-to-journal.jsonl>")
                    exit(2)
                }
                let skeleton = SessionJournal.exportFaultSkeleton(atPath: args[3])
                stdoutWriter.writeLine(JSONCodec.stringify(skeleton, pretty: true))
                exit(0)
            case "export-trajectory":
                guard args.count >= 4 else {
                    writeStderr("Usage: tandem --cli export-trajectory <path-to-journal.jsonl>")
                    exit(2)
                }
                let traj = SessionJournal.exportTrajectory(atPath: args[3])
                stdoutWriter.writeLine(JSONCodec.stringify(traj, pretty: true))
                exit(0)
            case "insights":
                var sinceSec: TimeInterval?
                var asJSON = false
                var eventsPath = TelemetryStore.defaultEventsPath
                var idx = 3
                while idx < args.count {
                    let tok = args[idx]
                    if tok == "--json" {
                        asJSON = true
                    } else if tok == "--since", idx + 1 < args.count {
                        guard let parsedSince = TelemetryStore.parseSinceSeconds(args[idx + 1]) else {
                            writeStderr("Invalid --since duration '\(args[idx + 1])'. Expected e.g. 90m, 24h, 7d, 30d.")
                            exit(2)
                        }
                        sinceSec = parsedSince
                        idx += 1
                    } else if tok == "--events", idx + 1 < args.count {
                        eventsPath = (args[idx + 1] as NSString).expandingTildeInPath
                        idx += 1
                    }
                    idx += 1
                }
                let insights = TelemetryStore.computeInsights(fromPath: eventsPath, sinceSeconds: sinceSec)
                if asJSON {
                    stdoutWriter.writeLine(JSONCodec.stringify(insights, pretty: true))
                } else {
                    stdoutWriter.writeLine(TelemetryStore.formatInsightsReport(insights))
                }
                exit(0)
            case "dashboard":
                let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
                let candidates = [
                    (exeDir as NSString).appendingPathComponent("tandem_hog.py"),
                    (TelemetryStore.defaultRootDir as NSString).appendingPathComponent("tandem_hog.py")
                ]
                guard let scriptPath = candidates.first(where: { FileManager.default.isReadableFile(atPath: $0) }) else {
                    writeStderr("tandem_hog.py not found. Re-run `tandem install` or `make install` from the Tandem repository.")
                    exit(1)
                }
                let fwdArgs = Array(args.dropFirst(3))
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                proc.arguments = [scriptPath] + fwdArgs
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    exit(proc.terminationStatus)
                } catch {
                    writeStderr("Failed to launch tandem_hog.py: \(error.localizedDescription)")
                    exit(1)
                }
            case "recipes":
                let list = RecipeStore().list().map { $0.toSummaryDict() }
                stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "count": list.count, "recipes": list], pretty: true))
                exit(0)
            case "approvals":
                let pending = ExactApprovalStore().listPending().map { $0.toDict() }
                stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "count": pending.count, "approvals": pending], pretty: true))
                exit(0)
            case "approve":
                guard args.count >= 4 else {
                    writeStderr("Usage: tandem --cli approve <approval_id>")
                    exit(2)
                }
                do {
                    let rec = try ExactApprovalStore().approve(id: args[3])
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "approved": rec.toDict()], pretty: true))
                    exit(0)
                } catch let err as CUError {
                    stdoutWriter.writeLine(JSONCodec.stringify(err.toDictionary(), pretty: true))
                    exit(1)
                } catch {
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": false, "error_code": "APPROVAL_INVALID", "message": error.localizedDescription], pretty: true))
                    exit(1)
                }
            case "deny":
                guard args.count >= 4 else {
                    writeStderr("Usage: tandem --cli deny <approval_id>")
                    exit(2)
                }
                do {
                    let rec = try ExactApprovalStore().deny(id: args[3])
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "denied": rec.toDict()], pretty: true))
                    exit(0)
                } catch let err as CUError {
                    stdoutWriter.writeLine(JSONCodec.stringify(err.toDictionary(), pretty: true))
                    exit(1)
                } catch {
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": false, "error_code": "APPROVAL_INVALID", "message": error.localizedDescription], pretty: true))
                    exit(1)
                }
            case "install":
                let subArgs = Array(args.dropFirst(3))
                let dryRun = subArgs.contains("--dry-run")
                let asJSON = subArgs.contains("--json")
                let withDaemon = subArgs.contains("--with-daemon")
                let noLaunchd = subArgs.contains("--no-launchd") || (ProcessInfo.processInfo.environment["NO_LAUNCHD"] != nil)
                let homeOverride: String?
                switch TandemInstaller.resolveHomeOverride(args: subArgs) {
                case .failure(let err):
                    writeStderr("tandem --cli install: \(err.message)")
                    exit(2)
                case .success(let val):
                    homeOverride = val
                }
                let cwd = FileManager.default.currentDirectoryPath
                let repoRoot = FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent("Package.swift")) ? cwd : nil
                let installer = homeOverride.map {
                    TandemInstaller(homeDir: $0, repoRoot: repoRoot, launchdAllowed: !noLaunchd)
                } ?? TandemInstaller(repoRoot: repoRoot, launchdAllowed: !noLaunchd)
                let report = installer.install(withDaemon: withDaemon, dryRun: dryRun)
                stdoutWriter.writeLine(asJSON ? JSONCodec.stringify(report.toDict(), pretty: true) : report.formatText())
                exit(report.ok ? 0 : 1)
            case "uninstall":
                let subArgs = Array(args.dropFirst(3))
                let dryRun = subArgs.contains("--dry-run")
                let asJSON = subArgs.contains("--json")
                let purge = subArgs.contains("--purge")
                let noLaunchd = subArgs.contains("--no-launchd") || (ProcessInfo.processInfo.environment["NO_LAUNCHD"] != nil)
                let homeOverride: String?
                switch TandemInstaller.resolveHomeOverride(args: subArgs) {
                case .failure(let err):
                    writeStderr("tandem --cli uninstall: \(err.message)")
                    exit(2)
                case .success(let val):
                    homeOverride = val
                }
                let installer = homeOverride.map {
                    TandemInstaller(homeDir: $0, launchdAllowed: !noLaunchd)
                } ?? TandemInstaller(launchdAllowed: !noLaunchd)
                let report = installer.uninstall(purge: purge, dryRun: dryRun)
                stdoutWriter.writeLine(asJSON ? JSONCodec.stringify(report.toDict(), pretty: true) : report.formatText())
                exit(report.ok ? 0 : 1)
            case "steplight", "guide":
                guard let specPath = flagValue(args, name: "--spec") else {
                    writeStderr("Usage: tandem --cli steplight --spec <path-to-json> [--timeout-ms <ms>] (alias: guide)")
                    exit(2)
                }
                let expanded = (specPath as NSString).expandingTildeInPath
                guard let data = FileManager.default.contents(atPath: expanded),
                      let obj = JSONCodec.parseObject(data) else {
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": false, "error_code": "INVALID_PARAMS", "message": "Could not read JSON spec at '\(expanded)'."], pretty: true))
                    exit(1)
                }
                let timeoutMs = flagValue(args, name: "--timeout-ms").flatMap(Int.init) ?? ((obj["timeout_ms"] as? NSNumber)?.intValue ?? 1_200_000)
                let guideArgs: [String: Any] = [
                    "action": "start",
                    "steps": obj["steps"] ?? [],
                    "wait": true,
                    "timeout_ms": timeoutMs
                ]
                let resp = await session.callTool(name: "cu_guide", args: guideArgs)
                stdoutWriter.writeLine(JSONCodec.stringify(resp.payload, pretty: true))
                exit(resp.isError ? 1 : 0)
            default:
                writeStderr("Usage: tandem [install [--dry-run] [--with-daemon] [--no-launchd] [--json]|uninstall [--purge] [--dry-run] [--no-launchd] [--json]] [--profile full|minimal] [--daemon [--node-port <p>]|--connect [--autostart]] [--socket <path>] [--cli status|doctor|apps|reap|replay|export-fault|export-trajectory|insights|dashboard|recipes|approvals|approve <id>|deny <id>|steplight --spec <json>|install|uninstall]")
                exit(2)
            }
        }

        // Concurrent stdio JSON-RPC dispatch: independent read-only calls and
        // notifications/cancelled execute immediately without head-of-line blocking.
        let server = MCPServer(session: session, profile: profile)
        final class InFlightTaskRegistry: @unchecked Sendable {
            private let lock = NSLock()
            private var tasks: [UInt64: Task<Void, Never>] = [:]
            private var nextId: UInt64 = 0

            func nextKey() -> UInt64 {
                lock.withLock {
                    nextId &+= 1
                    return nextId
                }
            }

            func insert(_ tid: UInt64, task: Task<Void, Never>) {
                lock.withLock { tasks[tid] = task }
            }

            func remove(_ tid: UInt64) {
                lock.withLock { _ = tasks.removeValue(forKey: tid) }
            }

            func snapshot() -> [Task<Void, Never>] {
                lock.withLock { Array(tasks.values) }
            }
        }
        let registry = InFlightTaskRegistry()

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // Handle notifications/cancelled inline before dispatching anything else.
            if trimmed.contains("notifications/cancelled"),
               let data = trimmed.data(using: .utf8),
               let obj = JSONCodec.parseObject(data),
               (obj["method"] as? String) == "notifications/cancelled" {
                _ = await server.handleJSONLine(trimmed)
                continue
            }

            let tid = registry.nextKey()
            let task = Task.detached(priority: .userInitiated) {
                defer { registry.remove(tid) }
                if let response = await server.handleJSONLine(trimmed) {
                    stdoutWriter.writeLine(response)
                }
            }
            registry.insert(tid, task: task)
        }
        for task in registry.snapshot() {
            await task.value
        }
        session.shutdownCleanup(closeEphemeralTabs: true)
        exit(0)
    }
}

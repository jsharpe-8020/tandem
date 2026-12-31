import Darwin
import Foundation

/// Report returned by `TandemInstaller.install(...)` and `TandemInstaller.uninstall(...)`.
public struct InstallReport: Sendable {
    public let ok: Bool
    public let action: String
    public let dryRun: Bool
    public let installedBin: String
    public let pathLinks: [String]
    public let agents: [[String: String]]
    public let launchAgent: String
    public let warnings: [String]

    public func toDict() -> [String: Any] {
        [
            "ok": ok,
            "action": action,
            "dry_run": dryRun,
            "installed_bin": installedBin,
            "path_links": pathLinks,
            "agents": agents,
            "launch_agent": launchAgent,
            "warnings": warnings
        ]
    }

    public func formatText() -> String {
        var lines: [String] = []
        let tag = dryRun ? " (dry-run)" : ""
        lines.append("Tandem \(action)\(tag): \(ok ? "OK" : "PARTIAL")")
        lines.append("  binary: \(installedBin)")
        if !pathLinks.isEmpty {
            lines.append("  links:  \(pathLinks.joined(separator: ", "))")
        }
        lines.append("  daemon: \(launchAgent)")
        lines.append("  agents:")
        for a in agents {
            let name = String(describing: a["agent"] ?? "").padding(toLength: 14, withPad: " ", startingAt: 0)
            let state = String(describing: a["status"] ?? "")
            let detail = String(describing: a["detail"] ?? "")
            lines.append("    - \(name) [\(state)] \(detail)")
        }
        if !warnings.isEmpty {
            lines.append("  warnings:")
            for w in warnings {
                lines.append("    ! \(w)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Multi-agent, idempotent installer modeled after Pond's `src/install.rs`.
/// - Atomic binary install (`tandem` + `agy-cu` compatibility symlink)
/// - Rolling backups (keep last 5, `0o600`) before editing any agent config
/// - Refuses to overwrite foreign `"computer-use"` MCP entries
/// - Cleans up legacy `"agy-cu"` entries pointing to Tandem
/// - Preserves comments in Codex TOML (`# tandem:start`/`# tandem:end`) and Hermes YAML
/// - Optional LaunchAgent uses `ProcessType: Standard` (never `Background`)
public final class TandemInstaller {
    public static let serverName = "computer-use"
    public static let claudeServerName = "tandem"
    public static let legacyServerName = "agy-cu"
    public static let launchAgentLabel = "com.8020lab.tandem"
    public static let backupsKept = 5
    public static let tomlStart = "# tandem:start"
    public static let tomlEnd = "# tandem:end"
    public static let legacyTomlStart = "# agy-cu:start"
    public static let legacyTomlEnd = "# agy-cu:end"

    public let homeDir: String
    public let executablePath: String
    public let repoRoot: String?
    public let launchdAllowed: Bool
    public let pathEnv: String

    private var fm: FileManager { FileManager.default }

    public struct HomeOverrideError: Error, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    public static func resolveAbsolutePath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// Strict parser for `--home <path>`, `--home=<path>`, and `TANDEM_HOME` (never silently falls back to real `~`).
    public static func resolveHomeOverride(
        args: [String],
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<String?, HomeOverrideError> {
        var found: String?
        var i = 0
        while i < args.count {
            let tok = args[i]
            if tok == "--home" {
                guard i + 1 < args.count else {
                    return .failure(HomeOverrideError("--home requires a non-empty directory path."))
                }
                let val = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty, !val.hasPrefix("-") else {
                    return .failure(HomeOverrideError("--home requires a valid directory path (got '\(args[i + 1])')."))
                }
                found = val
                i += 2
                continue
            }
            if tok.hasPrefix("--home=") {
                let rawVal = String(tok.dropFirst("--home=".count))
                let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty, !val.hasPrefix("-") else {
                    return .failure(HomeOverrideError("--home requires a valid directory path (got '\(rawVal)')."))
                }
                found = val
            }
            i += 1
        }
        if let f = found {
            return .success(resolveAbsolutePath(f))
        }
        if let envHome = env["TANDEM_HOME"] {
            let val = envHome.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else {
                return .failure(HomeOverrideError("TANDEM_HOME is set but empty."))
            }
            return .success(resolveAbsolutePath(val))
        }
        return .success(nil)
    }

    public init(
        homeDir: String = ProcessInfo.processInfo.environment["TANDEM_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory(),
        executablePath: String = CommandLine.arguments[0],
        repoRoot: String? = nil,
        launchdAllowed: Bool = (ProcessInfo.processInfo.environment["NO_LAUNCHD"] == nil),
        pathEnv: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) {
        self.homeDir = Self.resolveAbsolutePath(homeDir)
        self.executablePath = executablePath
        self.repoRoot = repoRoot
        self.launchdAllowed = launchdAllowed
        self.pathEnv = pathEnv
    }

    public var pluginDir: String {
        (homeDir as NSString).appendingPathComponent(".gemini/config/plugins/computer-use")
    }

    public var installedBinPath: String {
        (pluginDir as NSString).appendingPathComponent("bin/tandem")
    }

    public var dataDir: String {
        (homeDir as NSString).appendingPathComponent(".local/share/tandem")
    }

    public var cacheDir: String {
        (homeDir as NSString).appendingPathComponent(".cache/tandem")
    }

    public var backupsDir: String {
        (dataDir as NSString).appendingPathComponent("backups")
    }

    public var launchAgentPlistPath: String {
        (homeDir as NSString).appendingPathComponent("Library/LaunchAgents/\(Self.launchAgentLabel).plist")
    }

    private func isRealHome() -> Bool {
        let a = (homeDir as NSString).standardizingPath
        let b = (NSHomeDirectory() as NSString).standardizingPath
        return a == b
    }

    public func install(withDaemon: Bool = false, dryRun: Bool = false) -> InstallReport {
        var warnings: [String] = []
        var agents: [[String: String]] = []
        var pathLinks: [String] = []

        let targetBin = installedBinPath

        // 1. Binary + compatibility symlink + tandem_hog.py
        if !dryRun {
            do {
                try installBinary(to: targetBin)
            } catch {
                warnings.append("binary install failed: \(error.localizedDescription)")
            }
            installHelperScript(targetBinDir: (targetBin as NSString).deletingLastPathComponent)
        }

        // 2. PATH symlinks (`tandem` and `agy-cu`)
        pathLinks = installPathLinks(targetBin: targetBin, dryRun: dryRun, warnings: &warnings)

        // 3. Antigravity plugin bundle + dedup ~/.gemini/config/mcp_config.json
        agents.append(installAntigravity(targetBin: targetBin, dryRun: dryRun))

        // 4. External agent harnesses (auto-detect, skip absent, never overwrite foreign)
        agents.append(configureClaudeCode(targetBin: targetBin, on: true, dryRun: dryRun))
        agents.append(configureJSONAgent(
            name: "cursor",
            configPath: (homeDir as NSString).appendingPathComponent(".cursor/mcp.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".cursor"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: true,
            dryRun: dryRun
        ))
        agents.append(configureCodex(targetBin: targetBin, on: true, dryRun: dryRun))
        agents.append(configureJSONAgent(
            name: "gemini-cli",
            configPath: (homeDir as NSString).appendingPathComponent(".gemini/settings.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".gemini"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: true,
            dryRun: dryRun
        ))
        agents.append(configureJSONAgent(
            name: "vscode",
            configPath: (homeDir as NSString).appendingPathComponent("Library/Application Support/Code/User/mcp.json"),
            detectDir: (homeDir as NSString).appendingPathComponent("Library/Application Support/Code/User"),
            serversKey: "servers",
            includeTypeStdio: true,
            targetBin: targetBin,
            on: true,
            dryRun: dryRun
        ))
        agents.append(configureJSONAgent(
            name: "windsurf",
            configPath: (homeDir as NSString).appendingPathComponent(".codeium/windsurf/mcp_config.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".codeium/windsurf"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: true,
            dryRun: dryRun
        ))
        agents.append(configureHermes(targetBin: targetBin, on: true, dryRun: dryRun))

        // 5. Optional LaunchAgent daemon (`ProcessType: Standard`)
        let daemonStatus: String
        if withDaemon {
            daemonStatus = configureLaunchAgent(targetBin: targetBin, on: true, dryRun: dryRun, warnings: &warnings)
        } else {
            daemonStatus = fm.fileExists(atPath: launchAgentPlistPath) ? "kept_existing" : "not_requested"
        }

        // Any agent returning status=="error" must fail closed (ok=false + warning).
        for a in agents where a["status"] == "error" {
            let name = a["agent"] ?? "unknown"
            let detail = a["detail"] ?? "failed"
            warnings.append("\(name): \(detail)")
        }

        return InstallReport(
            ok: warnings.isEmpty,
            action: "install",
            dryRun: dryRun,
            installedBin: targetBin,
            pathLinks: pathLinks,
            agents: agents,
            launchAgent: daemonStatus,
            warnings: warnings
        )
    }

    public func uninstall(purge: Bool = false, dryRun: Bool = false) -> InstallReport {
        var warnings: [String] = []
        var agents: [[String: String]] = []
        let targetBin = installedBinPath

        // 1. Stop and remove LaunchAgent
        let daemonStatus = configureLaunchAgent(targetBin: targetBin, on: false, dryRun: dryRun, warnings: &warnings)

        // 2. Remove MCP entries owned by Tandem across all harnesses
        agents.append(configureClaudeCode(targetBin: targetBin, on: false, dryRun: dryRun))
        agents.append(configureJSONAgent(
            name: "cursor",
            configPath: (homeDir as NSString).appendingPathComponent(".cursor/mcp.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".cursor"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: false,
            dryRun: dryRun
        ))
        agents.append(configureCodex(targetBin: targetBin, on: false, dryRun: dryRun))
        agents.append(configureJSONAgent(
            name: "gemini-cli",
            configPath: (homeDir as NSString).appendingPathComponent(".gemini/settings.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".gemini"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: false,
            dryRun: dryRun
        ))
        agents.append(configureJSONAgent(
            name: "vscode",
            configPath: (homeDir as NSString).appendingPathComponent("Library/Application Support/Code/User/mcp.json"),
            detectDir: (homeDir as NSString).appendingPathComponent("Library/Application Support/Code/User"),
            serversKey: "servers",
            includeTypeStdio: true,
            targetBin: targetBin,
            on: false,
            dryRun: dryRun
        ))
        agents.append(configureJSONAgent(
            name: "windsurf",
            configPath: (homeDir as NSString).appendingPathComponent(".codeium/windsurf/mcp_config.json"),
            detectDir: (homeDir as NSString).appendingPathComponent(".codeium/windsurf"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: false,
            dryRun: dryRun
        ))
        agents.append(configureHermes(targetBin: targetBin, on: false, dryRun: dryRun))

        // 3. Remove PATH symlinks that point to our binary
        let removedLinks = removePathLinks(targetBin: targetBin, dryRun: dryRun)

        // 4. Remove Antigravity plugin dir
        if fm.fileExists(atPath: pluginDir) {
            if !dryRun {
                try? fm.removeItem(atPath: pluginDir)
            }
            agents.insert(["agent": "antigravity", "status": dryRun ? "would_remove" : "removed", "detail": pluginDir], at: 0)
        } else {
            agents.insert(["agent": "antigravity", "status": "absent", "detail": "not installed"], at: 0)
        }

        // 5. Purge data & cache dirs when requested
        if purge {
            for dir in [dataDir, cacheDir] where fm.fileExists(atPath: dir) {
                if !dryRun {
                    try? fm.removeItem(atPath: dir)
                }
            }
        }

        return InstallReport(
            ok: warnings.isEmpty,
            action: purge ? "uninstall --purge" : "uninstall",
            dryRun: dryRun,
            installedBin: targetBin,
            pathLinks: removedLinks,
            agents: agents,
            launchAgent: daemonStatus,
            warnings: warnings
        )
    }

    // MARK: - Binary & PATH Helpers

    private func installBinary(to dest: String) throws {
        let dir = (dest as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        let srcURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let dstURL = URL(fileURLWithPath: dest).resolvingSymlinksInPath()
        if srcURL.path != dstURL.path && fm.fileExists(atPath: srcURL.path) {
            let tmp = "\(dest).new.\(getpid())"
            try? fm.removeItem(atPath: tmp)
            try fm.copyItem(atPath: srcURL.path, toPath: tmp)
            _ = Darwin.chmod(tmp, 0o755)
            _ = runCommand("/usr/bin/codesign", ["--force", "--sign", "-", "-i", Self.launchAgentLabel, tmp])
            guard Darwin.rename(tmp, dest) == 0 else {
                let e = errno
                try? fm.removeItem(atPath: tmp)
                throw CUError(.actionFailed, "Failed to replace \(dest) (errno=\(e)).")
            }
        }

        // Compatibility symlink: agy-cu -> tandem
        let alias = (dir as NSString).appendingPathComponent("agy-cu")
        if (try? fm.destinationOfSymbolicLink(atPath: alias)) != "tandem" {
            try? fm.removeItem(atPath: alias)
            try? fm.createSymbolicLink(atPath: alias, withDestinationPath: "tandem")
        }
    }

    private func installHelperScript(targetBinDir: String) {
        let exeDir = (executablePath as NSString).deletingLastPathComponent
        var candidates: [String] = [
            (exeDir as NSString).appendingPathComponent("tandem_hog.py")
        ]
        if let root = repoRoot {
            candidates.insert((root as NSString).appendingPathComponent("scripts/tandem_hog.py"), at: 0)
        }
        guard let src = candidates.first(where: { fm.isReadableFile(atPath: $0) }) else { return }

        let telemetryDir = (dataDir as NSString).appendingPathComponent("telemetry")
        try? fm.createDirectory(atPath: telemetryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(dataDir, 0o700)
        _ = Darwin.chmod(telemetryDir, 0o700)

        for dst in [
            (targetBinDir as NSString).appendingPathComponent("tandem_hog.py"),
            (dataDir as NSString).appendingPathComponent("tandem_hog.py")
        ] {
            if (src as NSString).standardizingPath == (dst as NSString).standardizingPath { continue }
            let tmp = "\(dst).new.\(getpid())"
            try? fm.removeItem(atPath: tmp)
            if (try? fm.copyItem(atPath: src, toPath: tmp)) != nil {
                _ = Darwin.chmod(tmp, 0o755)
                _ = Darwin.rename(tmp, dst)
            }
        }
    }

    private func preferredCommandDirs() -> [String] {
        let localBin = (homeDir as NSString).appendingPathComponent(".local/bin")
        if !isRealHome() {
            return [localBin]
        }
        let entries = pathEnv.split(separator: ":").map(String.init)
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", localBin]
        if entries.contains(localBin) {
            dirs.insert(localBin, at: 0)
        }
        return dirs
    }

    private func installPathLinks(targetBin: String, dryRun: Bool, warnings: inout [String]) -> [String] {
        let dirs = preferredCommandDirs()
        var chosenDir: String?
        for (i, d) in dirs.enumerated() {
            let candidate = (d as NSString).appendingPathComponent("tandem")
            if (try? fm.destinationOfSymbolicLink(atPath: candidate)) == targetBin {
                chosenDir = d
                break
            }
            if fm.fileExists(atPath: candidate) || (try? fm.attributesOfItem(atPath: candidate)) != nil {
                continue
            }
            if i + 1 == dirs.count || fm.isWritableFile(atPath: d) {
                chosenDir = d
                break
            }
        }
        guard let dir = chosenDir else {
            warnings.append("No writable PATH directory found for tandem symlink.")
            return []
        }
        var linked: [String] = []
        for linkName in ["tandem", "agy-cu"] {
            let linkPath = (dir as NSString).appendingPathComponent(linkName)
            let currentDest = try? fm.destinationOfSymbolicLink(atPath: linkPath)
            if currentDest == targetBin {
                linked.append(linkPath)
                continue
            }
            if fm.fileExists(atPath: linkPath) || currentDest != nil {
                // Never clobber a foreign file or symlink.
                continue
            }
            if !dryRun {
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
                if (try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: targetBin)) != nil {
                    linked.append(linkPath)
                }
            } else {
                linked.append(linkPath)
            }
        }
        return linked
    }

    private func removePathLinks(targetBin: String, dryRun: Bool) -> [String] {
        var removed: [String] = []
        let targetStd = (targetBin as NSString).standardizingPath
        for dir in preferredCommandDirs() {
            for linkName in ["tandem", "agy-cu"] {
                let linkPath = (dir as NSString).appendingPathComponent(linkName)
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: linkPath) else { continue }
                let resolvedDest: String
                if dest.hasPrefix("/") {
                    resolvedDest = (dest as NSString).standardizingPath
                } else {
                    resolvedDest = ((dir as NSString).appendingPathComponent(dest) as NSString).standardizingPath
                }
                let finalTarget = URL(fileURLWithPath: resolvedDest).resolvingSymlinksInPath().path
                guard resolvedDest == targetStd || finalTarget == targetStd else { continue }
                if !dryRun {
                    try? fm.removeItem(atPath: linkPath)
                }
                removed.append(linkPath)
            }
        }
        return removed
    }

    // MARK: - Rolling Backups & Atomic Writes

    private static func shortPathHash(_ raw: String) -> String {
        var hash: UInt32 = 2166136261
        for b in raw.utf8 {
            hash ^= UInt32(b)
            hash &*= 16777619
        }
        return String(format: "%08x", hash)
    }

    private func backupFileIfExists(_ path: String) {
        guard fm.fileExists(atPath: path), let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        try? fm.createDirectory(atPath: backupsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(backupsDir, 0o700)

        let stdPath = (path as NSString).standardizingPath
        let safeBase = (stdPath as NSString).lastPathComponent.replacingOccurrences(of: " ", with: "_")
        let prefix = "\(safeBase).\(Self.shortPathHash(stdPath))"
        let stamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let bakPath = (backupsDir as NSString).appendingPathComponent("\(prefix).\(stamp).bak")
        let _ = try? atomicWrite(data: data, to: bakPath, mode: 0o600)

        // Retain newest `backupsKept` backups per unique config path hash.
        guard let entries = try? fm.contentsOfDirectory(atPath: backupsDir) else { return }
        let matching = entries.filter { $0.hasPrefix("\(prefix).") && $0.hasSuffix(".bak") }.sorted()
        if matching.count > Self.backupsKept {
            for old in matching.prefix(matching.count - Self.backupsKept) {
                try? fm.removeItem(atPath: (backupsDir as NSString).appendingPathComponent(old))
            }
        }
    }

    private func atomicWrite(data: Data, to path: String, mode: mode_t = 0o600) throws {
        let dir = (path as NSString).deletingLastPathComponent
        var dirSt = stat()
        if Darwin.lstat(dir, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) == S_IFLNK {
            throw CUError(.actionFailed, "Refusing symlinked directory '\(dir)'.")
        }
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        if Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            throw CUError(.actionFailed, "Refusing to overwrite symlink '\(path)'.")
        }
        let tmp = "\(path).tandem-tmp.\(getpid())"
        let fd = Darwin.open(tmp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to open temp file '\(tmp)' (errno=\(errno)).")
        }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n <= 0 { ok = false; break }
                off += n
            }
        }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
        guard ok else {
            _ = Darwin.unlink(tmp)
            throw CUError(.actionFailed, "Short write to '\(tmp)'.")
        }
        _ = Darwin.chmod(tmp, mode)
        guard Darwin.rename(tmp, path) == 0 else {
            let err = errno
            _ = Darwin.unlink(tmp)
            throw CUError(.actionFailed, "Failed to replace '\(path)' (errno=\(err)).")
        }
    }

    // MARK: - Ownership Checks

    private func isOurCommand(_ command: String?, targetBin: String) -> Bool {
        guard let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else { return false }
        let expanded = (cmd as NSString).expandingTildeInPath
        if expanded == targetBin { return true }
        let base = (expanded as NSString).lastPathComponent
        if (base == "tandem" || base == "agy-cu") && (expanded.contains("computer-use/bin") || expanded.contains("/.local/bin") || expanded.contains("/opt/homebrew/bin") || expanded.contains("/usr/local/bin")) {
            return true
        }
        return false
    }

    // MARK: - Antigravity

    private func installAntigravity(targetBin: String, dryRun: Bool) -> [String: String] {
        let skillDir = (pluginDir as NSString).appendingPathComponent("skills/computer-use")
        let mcpCfgPath = (pluginDir as NSString).appendingPathComponent("mcp_config.json")
        let rootMcpPath = (homeDir as NSString).appendingPathComponent(".gemini/config/mcp_config.json")

        let mcpObj: [String: Any] = [
            "mcpServers": [
                Self.serverName: [
                    "command": targetBin,
                    "args": [] as [String]
                ]
            ]
        ]

        if !dryRun {
            try? fm.createDirectory(atPath: skillDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            if let data = (JSONCodec.stringify(mcpObj, pretty: true) + "\n").data(using: .utf8) {
                try? atomicWrite(data: data, to: mcpCfgPath, mode: 0o600)
            }
            let exeDir = (executablePath as NSString).deletingLastPathComponent
            let dmgPluginDir = ((exeDir as NSString).appendingPathComponent("../Resources/plugin") as NSString).standardizingPath
            let pluginCandidates: [String] = {
                var list: [String] = [dmgPluginDir]
                if let root = repoRoot {
                    list.insert((root as NSString).appendingPathComponent("plugin"), at: 0)
                }
                return list
            }()
            if let sourcePlugin = pluginCandidates.first(where: { fm.fileExists(atPath: ($0 as NSString).appendingPathComponent("plugin.json")) }) {
                let pSrc = (sourcePlugin as NSString).appendingPathComponent("plugin.json")
                let sSrc = (sourcePlugin as NSString).appendingPathComponent("skills/computer-use/SKILL.md")
                if let pData = try? Data(contentsOf: URL(fileURLWithPath: pSrc)) {
                    try? atomicWrite(data: pData, to: (pluginDir as NSString).appendingPathComponent("plugin.json"), mode: 0o644)
                }
                if let sData = try? Data(contentsOf: URL(fileURLWithPath: sSrc)) {
                    try? atomicWrite(data: sData, to: (skillDir as NSString).appendingPathComponent("SKILL.md"), mode: 0o644)
                }
            }
            // Deduplicate computer-use from ~/.gemini/config/mcp_config.json if it exists and is ours.
            if fm.fileExists(atPath: rootMcpPath),
               let raw = try? Data(contentsOf: URL(fileURLWithPath: rootMcpPath)),
               var json = JSONCodec.parseObject(raw),
               var servers = json["mcpServers"] as? [String: Any],
               let entry = servers[Self.serverName] as? [String: Any],
               isOurCommand(entry["command"] as? String, targetBin: targetBin) {
                backupFileIfExists(rootMcpPath)
                servers.removeValue(forKey: Self.serverName)
                json["mcpServers"] = servers
                if let outData = (JSONCodec.stringify(json, pretty: true) + "\n").data(using: .utf8) {
                    try? atomicWrite(data: outData, to: rootMcpPath, mode: 0o600)
                }
            }
        }
        return [
            "agent": "antigravity",
            "status": dryRun ? "would_install" : "installed",
            "detail": mcpCfgPath
        ]
    }

    // MARK: - Claude Code

    private func configureClaudeCode(targetBin: String, on: Bool, dryRun: Bool) -> [String: String] {
        let claudeJsonPath = (homeDir as NSString).appendingPathComponent(".claude.json")
        if isRealHome(), let claudeBin = findOnPath("claude") {
            // Claude Code reserves the server name "computer-use"; register under "tandem".
            let have = runCommand(claudeBin, ["mcp", "get", Self.claudeServerName])
            let exists = (have.exitCode == 0)
            let isOurs = exists && (
                have.output.contains(targetBin)
                || have.output.contains("/computer-use/bin/tandem")
                || have.output.contains("/computer-use/bin/agy-cu")
                || have.output.contains("/.local/bin/tandem")
            )
            if exists && !isOurs {
                return ["agent": "claude-code", "status": "refused_foreign", "detail": "existing '\(Self.claudeServerName)' runs another binary"]
            }
            if on {
                if isOurs {
                    return ["agent": "claude-code", "status": "already_installed", "detail": "claude mcp (user scope, name=\(Self.claudeServerName))"]
                }
                if !dryRun {
                    let res = runCommand(claudeBin, ["mcp", "add", "--scope", "user", Self.claudeServerName, "--", targetBin])
                    if res.exitCode != 0 {
                        return ["agent": "claude-code", "status": "error", "detail": res.output]
                    }
                }
                return ["agent": "claude-code", "status": dryRun ? "would_install" : "installed", "detail": "claude mcp (user scope, name=\(Self.claudeServerName))"]
            } else {
                if isOurs && !dryRun {
                    _ = runCommand(claudeBin, ["mcp", "remove", "--scope", "user", Self.claudeServerName])
                }
                return ["agent": "claude-code", "status": isOurs ? (dryRun ? "would_remove" : "removed") : "absent", "detail": "claude mcp (user scope, name=\(Self.claudeServerName))"]
            }
        }
        return configureJSONAgent(
            name: "claude-code",
            configPath: claudeJsonPath,
            detectDir: (homeDir as NSString).appendingPathComponent(".claude"),
            serversKey: "mcpServers",
            includeTypeStdio: false,
            targetBin: targetBin,
            on: on,
            dryRun: dryRun
        )
    }

    // MARK: - JSON MCP Configs (Cursor, Gemini CLI, VS Code, Windsurf, Claude fallback)

    private func configureJSONAgent(
        name: String,
        configPath: String,
        detectDir: String,
        serversKey: String,
        includeTypeStdio: Bool,
        targetBin: String,
        on: Bool,
        dryRun: Bool
    ) -> [String: String] {
        let detected = fm.fileExists(atPath: detectDir) || fm.fileExists(atPath: configPath)
        guard detected else {
            return ["agent": name, "status": "skipped", "detail": "not installed"]
        }

        var root: [String: Any] = [:]
        if fm.fileExists(atPath: configPath) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
                  let parsed = JSONCodec.parseObject(data) else {
                return ["agent": name, "status": "unreadable", "detail": configPath]
            }
            root = parsed
        } else if !on {
            return ["agent": name, "status": "absent", "detail": configPath]
        }

        var servers = (root[serversKey] as? [String: Any]) ?? [:]
        var changed = false

        // Migrate / clean up legacy `agy-cu` entry if it points to Tandem.
        if let legacyEntry = servers[Self.legacyServerName] as? [String: Any],
           isOurCommand(legacyEntry["command"] as? String, targetBin: targetBin) {
            servers.removeValue(forKey: Self.legacyServerName)
            changed = true
        }

        if let existing = servers[Self.serverName] as? [String: Any] {
            if !isOurCommand(existing["command"] as? String, targetBin: targetBin) {
                return ["agent": name, "status": "refused_foreign", "detail": "\(configPath) has a foreign '\(Self.serverName)' entry"]
            }
            if !on {
                servers.removeValue(forKey: Self.serverName)
                changed = true
            } else if !changed && (existing["command"] as? String) == targetBin {
                return ["agent": name, "status": "already_installed", "detail": configPath]
            }
        } else if !on {
            if changed && !dryRun {
                root[serversKey] = servers
                backupFileIfExists(configPath)
                if let out = (JSONCodec.stringify(root, pretty: true) + "\n").data(using: .utf8) {
                    try? atomicWrite(data: out, to: configPath, mode: 0o600)
                }
            }
            return ["agent": name, "status": changed ? (dryRun ? "would_remove" : "removed") : "absent", "detail": configPath]
        }

        if on {
            var entry = (servers[Self.serverName] as? [String: Any]) ?? ["args": [] as [String]]
            entry["command"] = targetBin
            if entry["args"] == nil { entry["args"] = [] as [String] }
            if includeTypeStdio { entry["type"] = "stdio" }
            servers[Self.serverName] = entry
            changed = true
        }

        if changed && !dryRun {
            root[serversKey] = servers
            backupFileIfExists(configPath)
            guard let out = (JSONCodec.stringify(root, pretty: true) + "\n").data(using: .utf8) else {
                return ["agent": name, "status": "error", "detail": "JSON encode failed"]
            }
            do {
                try atomicWrite(data: out, to: configPath, mode: 0o600)
            } catch {
                return ["agent": name, "status": "error", "detail": error.localizedDescription]
            }
        }
        let status: String = on ? (dryRun ? "would_install" : "installed") : (dryRun ? "would_remove" : "removed")
        return ["agent": name, "status": status, "detail": configPath]
    }

    // MARK: - Codex TOML Marker Block

    private static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Stateful TOML stripper: blanks multiline `"""` / `'''` string contents and removes `#` comments outside quotes.
    private static func stripTOMLCommentsAndMultilineStrings(_ text: String) -> [String] {
        let chars = Array(normalizeNewlines(text))
        var lines: [String] = []
        var cur = ""
        var inBasic = false
        var inLiteral = false
        var inMultiBasic = false
        var inMultiLiteral = false
        var inComment = false
        var escaped = false
        var i = 0

        func startsTriple(at idx: Int, quote: Character) -> Bool {
            idx + 2 < chars.count && chars[idx] == quote && chars[idx + 1] == quote && chars[idx + 2] == quote
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\n" {
                lines.append(cur)
                cur = ""
                inComment = false
                inBasic = false
                inLiteral = false
                escaped = false
                i += 1
                continue
            }
            if inComment {
                i += 1
                continue
            }
            if inMultiBasic {
                if escaped {
                    escaped = false
                    i += 1
                    continue
                }
                if ch == "\\" {
                    escaped = true
                    i += 1
                    continue
                }
                if startsTriple(at: i, quote: "\"") {
                    inMultiBasic = false
                    cur.append("\"\"")
                    i += 3
                    continue
                }
                i += 1
                continue
            }
            if inMultiLiteral {
                if startsTriple(at: i, quote: "'") {
                    inMultiLiteral = false
                    cur.append("''")
                    i += 3
                    continue
                }
                i += 1
                continue
            }
            if inBasic {
                cur.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasic = false
                }
                i += 1
                continue
            }
            if inLiteral {
                cur.append(ch)
                if ch == "'" {
                    inLiteral = false
                }
                i += 1
                continue
            }
            if ch == "#" {
                inComment = true
                i += 1
                continue
            }
            if startsTriple(at: i, quote: "\"") {
                inMultiBasic = true
                cur.append("\"\"")
                i += 3
                continue
            }
            if startsTriple(at: i, quote: "'") {
                inMultiLiteral = true
                cur.append("''")
                i += 3
                continue
            }
            if ch == "\"" {
                inBasic = true
                cur.append(ch)
                i += 1
                continue
            }
            if ch == "'" {
                inLiteral = true
                cur.append(ch)
                i += 1
                continue
            }
            cur.append(ch)
            i += 1
        }
        lines.append(cur)
        return lines
    }

    private static func parseTOMLKeySegments(_ raw: String) -> [String]? {
        let chars = Array(raw.trimmingCharacters(in: .whitespaces))
        guard !chars.isEmpty else { return nil }
        var segs: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var quoted = false
        var sawContent = false

        func flush() -> Bool {
            let trimmed = quoted ? cur : cur.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty && !quoted { return false }
            segs.append(trimmed)
            cur = ""
            quoted = false
            sawContent = false
            return true
        }

        for ch in chars {
            if inDouble {
                if escaped {
                    cur.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                } else {
                    cur.append(ch)
                }
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    cur.append(ch)
                }
                continue
            }
            if ch == "." {
                if !flush() { return nil }
                continue
            }
            if ch == "\"" {
                if sawContent && !cur.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
                cur = ""
                inDouble = true
                quoted = true
                sawContent = true
                continue
            }
            if ch == "'" {
                if sawContent && !cur.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
                cur = ""
                inSingle = true
                quoted = true
                sawContent = true
                continue
            }
            if !ch.isWhitespace {
                if quoted { return nil }
                sawContent = true
            }
            if !quoted {
                cur.append(ch)
            }
        }
        if inDouble || inSingle || escaped { return nil }
        if !flush() { return nil }
        return segs
    }

    private static func splitFirstEqualsOutsideQuotes(_ line: String) -> (String, String)? {
        let chars = Array(line)
        var inSingle = false
        var inDouble = false
        var escaped = false
        for i in 0..<chars.count {
            let ch = chars[i]
            if inDouble {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true; continue }
            if ch == "'" { inSingle = true; continue }
            if ch == "=" {
                return (String(chars[..<i]), String(chars[(i + 1)...]))
            }
        }
        return nil
    }

    private static func inlineTableTopLevelKeys(_ rhs: String) -> [[String]] {
        let trimmed = rhs.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{") else { return [] }
        let chars = Array(trimmed.dropFirst())
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        var part = ""
        var entries: [String] = []
        for ch in chars {
            if inDouble {
                part.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                part.append(ch)
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true; part.append(ch); continue }
            if ch == "'" { inSingle = true; part.append(ch); continue }
            if ch == "{" || ch == "[" { depth += 1; part.append(ch); continue }
            if ch == "}" {
                if depth == 0 {
                    entries.append(part)
                    break
                }
                depth -= 1
                part.append(ch)
                continue
            }
            if ch == "]" {
                depth = max(0, depth - 1)
                part.append(ch)
                continue
            }
            if ch == "," && depth == 0 {
                entries.append(part)
                part = ""
                continue
            }
            part.append(ch)
        }
        return entries.compactMap { entry in
            guard let (k, _) = splitFirstEqualsOutsideQuotes(entry) else { return nil }
            return parseTOMLKeySegments(k)
        }
    }

    /// True if active (non-comment, non-multiline-string) TOML defines `mcp_servers.computer-use` via table header, nested key, dotted key, or inline table.
    public static func hasForeignCodexServer(_ text: String) -> Bool {
        let lines = stripTOMLCommentsAndMultilineStrings(text)
        var currentTable: [String] = []

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("[[") && trimmed.hasSuffix("]]") && trimmed.count >= 4 {
                let inner = String(trimmed.dropFirst(2).dropLast(2))
                if let segs = parseTOMLKeySegments(inner) {
                    currentTable = segs
                    if segs.count >= 2 && segs[0] == "mcp_servers" && segs[1] == serverName {
                        return true
                    }
                }
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 {
                let inner = String(trimmed.dropFirst().dropLast())
                if let segs = parseTOMLKeySegments(inner) {
                    currentTable = segs
                    if segs.count >= 2 && segs[0] == "mcp_servers" && segs[1] == serverName {
                        return true
                    }
                }
                continue
            }

            if let (lhs, rhs) = splitFirstEqualsOutsideQuotes(trimmed),
               let keySegs = parseTOMLKeySegments(lhs) {
                let full = currentTable + keySegs
                if full.count >= 2 && full[0] == "mcp_servers" && full[1] == serverName {
                    return true
                }
                if full == ["mcp_servers"] {
                    for innerSegs in inlineTableTopLevelKeys(rhs) {
                        if let first = innerSegs.first, first == serverName {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    public static func editCodexTOML(_ text: String, targetBin: String, on: Bool) -> String {
        func isExactServerHeader(_ line: String, target: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("[") && t.hasSuffix("]") && !t.hasPrefix("[[") else { return false }
            let inner = String(t.dropFirst().dropLast())
            guard let segs = parseTOMLKeySegments(inner) else { return false }
            return segs == ["mcp_servers", target]
        }
        func isManagedKeyLine(_ line: String) -> Bool {
            guard let (lhs, _) = splitFirstEqualsOutsideQuotes(line) else { return false }
            let k = lhs.trimmingCharacters(in: .whitespaces)
            return k == "command" || k == "args"
        }
        func stripBlock(_ input: String, start: String, end: String, expectedServer: String) -> String {
            var lines = input.components(separatedBy: "\n")
            while let sIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == start }) {
                if let eIdx = lines[sIdx...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == end }) {
                    lines.removeSubrange(sIdx...eIdx)
                } else {
                    // Unclosed start marker: remove ONLY the marker line and, if immediately followed by exact
                    // `[mcp_servers.<expectedServer>]`, its contiguous `command` / `args` lines.
                    var endIdx = sIdx
                    let nextIdx = sIdx + 1
                    if nextIdx < lines.count && isExactServerHeader(lines[nextIdx], target: expectedServer) {
                        endIdx = nextIdx
                        var idx = nextIdx + 1
                        while idx < lines.count {
                            let t = lines[idx].trimmingCharacters(in: .whitespaces)
                            if t.isEmpty || t.hasPrefix("[") || !isManagedKeyLine(t) {
                                break
                            }
                            endIdx = idx
                            idx += 1
                        }
                    }
                    lines.removeSubrange(sIdx...endIdx)
                }
            }
            return lines.joined(separator: "\n")
        }
        let normalized = normalizeNewlines(text)
        var cleaned = stripBlock(normalized, start: legacyTomlStart, end: legacyTomlEnd, expectedServer: legacyServerName)
        cleaned = stripBlock(cleaned, start: tomlStart, end: tomlEnd, expectedServer: serverName)
        while cleaned.contains("\n\n\n") {
            cleaned = cleaned.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        cleaned = cleaned.trimmingCharacters(in: .newlines)
        guard on else {
            return cleaned.isEmpty ? "" : cleaned + "\n"
        }
        let escapedBin = targetBin.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let block = """
        \(tomlStart)
        [mcp_servers.\(serverName)]
        command = "\(escapedBin)"
        args = []
        \(tomlEnd)
        """
        return (cleaned.isEmpty ? "" : cleaned + "\n\n") + block + "\n"
    }

    private func configureCodex(targetBin: String, on: Bool, dryRun: Bool) -> [String: String] {
        let dir = (homeDir as NSString).appendingPathComponent(".codex")
        let cfgPath = (dir as NSString).appendingPathComponent("config.toml")
        guard fm.fileExists(atPath: dir) || fm.fileExists(atPath: cfgPath) else {
            return ["agent": "codex", "status": "skipped", "detail": "not installed"]
        }
        let existing = (try? String(contentsOfFile: cfgPath, encoding: .utf8)) ?? ""
        if !on && !existing.contains(Self.tomlStart) && !existing.contains(Self.legacyTomlStart) {
            return ["agent": "codex", "status": "absent", "detail": cfgPath]
        }
        // Refuse foreign unmanaged [mcp_servers.computer-use] table or dotted key outside our markers (ignoring comments).
        let outsideMarkers = Self.editCodexTOML(existing, targetBin: targetBin, on: false)
        if Self.hasForeignCodexServer(outsideMarkers) {
            return ["agent": "codex", "status": "refused_foreign", "detail": "\(cfgPath) has an unmanaged [mcp_servers.\(Self.serverName)] block"]
        }
        let updated = Self.editCodexTOML(existing, targetBin: targetBin, on: on)
        if updated == existing {
            return ["agent": "codex", "status": on ? "already_installed" : "absent", "detail": cfgPath]
        }
        if !dryRun, let data = updated.data(using: .utf8) {
            backupFileIfExists(cfgPath)
            do {
                try atomicWrite(data: data, to: cfgPath, mode: 0o600)
            } catch {
                return ["agent": "codex", "status": "error", "detail": error.localizedDescription]
            }
        }
        return ["agent": "codex", "status": on ? (dryRun ? "would_install" : "installed") : (dryRun ? "would_remove" : "removed"), "detail": cfgPath]
    }

    // MARK: - Hermes Line-Preserving YAML

    public struct YAMLEditError: Error, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var out = ""
        for ch in line {
            if inDouble {
                out.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                out.append(ch)
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true; out.append(ch); continue }
            if ch == "'" { inSingle = true; out.append(ch); continue }
            if ch == "#" { break }
            out.append(ch)
        }
        return out
    }

    private static func matchYAMLKey(_ line: String, name: String, indent: Int) -> (rest: String, quoted: Bool)? {
        let prefix = String(repeating: " ", count: indent)
        guard line.hasPrefix(prefix) else { return nil }
        let afterIndent = String(line.dropFirst(indent))
        let candidates: [(String, Bool)] = [
            (name, false),
            ("\"\(name)\"", true),
            ("'\(name)'", true)
        ]
        for (tok, isQuoted) in candidates {
            guard afterIndent.hasPrefix(tok) else { continue }
            let afterTok = afterIndent.dropFirst(tok.count)
            let trimmedLeft = afterTok.drop(while: { $0 == " " || $0 == "\t" })
            if trimmedLeft.hasPrefix(":") {
                return (String(trimmedLeft.dropFirst()), isQuoted)
            }
        }
        return nil
    }

    public static func editHermesYAML(_ text: String, targetBin: String, on: Bool) -> Result<String, YAMLEditError> {
        let normalized = normalizeNewlines(text)
        let lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        let keyMatches = lines.indices.compactMap { idx -> (idx: Int, rest: String, quoted: Bool)? in
            guard let m = matchYAMLKey(lines[idx], name: "mcp_servers", indent: 0) else { return nil }
            return (idx, m.rest, m.quoted)
        }
        if keyMatches.count > 1 {
            return .failure(YAMLEditError("multiple top-level mcp_servers keys"))
        }

        let isContent: (String) -> Bool = { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("#")
        }
        let indentOf: (String) -> Int = { line in
            line.prefix(while: { $0 == " " }).count
        }
        let escapedCmd = targetBin.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")

        guard let topMatch = keyMatches.first else {
            guard on else { return .success(normalized) }
            let trimmed = normalized.trimmingCharacters(in: .newlines)
            let block = "mcp_servers:\n  \(serverName):\n    command: \"\(escapedCmd)\"\n    args: []\n"
            return .success(trimmed.isEmpty ? block : trimmed + "\n\n" + block)
        }
        if topMatch.quoted {
            return .failure(YAMLEditError("quoted mcp_servers key is not editable line-by-line"))
        }
        let keyIdx = topMatch.idx

        let afterKey = stripYAMLComment(topMatch.rest)
        if isContent(afterKey) {
            return .failure(YAMLEditError("inline mcp_servers value is not editable line-by-line"))
        }

        let sectionEnd = (keyIdx + 1..<lines.count).first(where: { idx in
            let line = lines[idx]
            guard isContent(line) else { return false }
            let t = line.trimmingCharacters(in: .whitespaces)
            return indentOf(line) == 0 && t != "-" && !t.hasPrefix("- ")
        }) ?? lines.count
        let contentEnd = (keyIdx + 1..<sectionEnd).reversed().first(where: { isContent(lines[$0]) }).map { $0 + 1 } ?? (keyIdx + 1)

        // Reject block sequences or unindented items under `mcp_servers:` before computing child indent.
        if (keyIdx + 1..<contentEnd).contains(where: { idx in
            let line = lines[idx]
            guard isContent(line) else { return false }
            let t = line.trimmingCharacters(in: .whitespaces)
            return indentOf(line) == 0 || t == "-" || t.hasPrefix("- ")
        }) {
            return .failure(YAMLEditError("mcp_servers is not a YAML mapping"))
        }

        let indent = (keyIdx + 1..<contentEnd).first(where: { isContent(lines[$0]) }).map { indentOf(lines[$0]) } ?? 2
        let indentStr = String(repeating: " ", count: indent)
        let innerStr = String(repeating: " ", count: indent * 2)

        func keyMatch(_ line: String, name: String) -> String? {
            matchYAMLKey(line, name: name, indent: indent)?.rest
        }

        func span(for name: String, in arr: [String], endBound: Int) -> Range<Int>? {
            let safeEnd = min(endBound, arr.count)
            guard keyIdx + 1 < safeEnd else { return nil }
            guard let start = (keyIdx + 1..<safeEnd).first(where: {
                guard let rest = keyMatch(arr[$0], name: name) else { return false }
                return !isContent(stripYAMLComment(rest))
            }) else {
                return nil
            }
            let next = (start + 1..<safeEnd).first(where: { isContent(arr[$0]) && indentOf(arr[$0]) <= indent }) ?? safeEnd
            let last = (start..<next).reversed().first(where: { isContent(arr[$0]) }) ?? start
            return start..<(last + 1)
        }

        func sliceIsOurs(_ slice: ArraySlice<String>) -> Bool {
            let children = slice.dropFirst().filter { isContent($0) }
            guard let childIndent = children.map({ indentOf($0) }).min(), childIndent > indent else {
                return false
            }
            return children.contains { l in
                guard indentOf(l) == childIndent else { return false }
                guard let m = matchYAMLKey(l, name: "command", indent: childIndent) else { return false }
                let val = stripYAMLComment(m.rest)
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return val == targetBin || val.contains("/computer-use/bin/tandem") || val.contains("/computer-use/bin/agy-cu")
            }
        }

        // Reject inline foreign entries (`computer-use: {}`, `"computer-use": {}`, `'computer-use': {}`, `"computer-use" : {}`).
        if (keyIdx + 1..<contentEnd).contains(where: {
            guard let rest = keyMatch(lines[$0], name: serverName) else { return false }
            return isContent(stripYAMLComment(rest))
        }) {
            return .failure(YAMLEditError("inline \(serverName) entry"))
        }

        var out = lines
        var dynamicEnd = contentEnd
        var removedAny = false

        // Migrate/remove Tandem-owned legacy `agy-cu` entry while leaving any foreign `agy-cu` untouched.
        if let legacyRange = span(for: legacyServerName, in: out, endBound: dynamicEnd),
           sliceIsOurs(out[legacyRange]) {
            out.removeSubrange(legacyRange)
            dynamicEnd -= legacyRange.count
            removedAny = true
        }

        if let existingRange = span(for: serverName, in: out, endBound: dynamicEnd) {
            if !sliceIsOurs(out[existingRange]) {
                return .failure(YAMLEditError("foreign \(serverName) entry"))
            }
            out.removeSubrange(existingRange)
            dynamicEnd -= existingRange.count
            removedAny = true
        }

        if on {
            let entryLines = [
                "\(indentStr)\(serverName):",
                "\(innerStr)command: \"\(escapedCmd)\"",
                "\(innerStr)args: []"
            ]
            let insertAt = min(keyIdx + 1, out.count)
            out.insert(contentsOf: entryLines, at: insertAt)
        } else if removedAny {
            // Only remove the bare `mcp_servers:` header if Tandem actually removed a child entry and zero remain.
            let newSectionEnd = (keyIdx + 1..<out.count).first(where: { isContent(out[$0]) && indentOf(out[$0]) == 0 && !out[$0].hasPrefix("-") }) ?? out.count
            let hasRemaining = (keyIdx + 1..<newSectionEnd).contains(where: { isContent(out[$0]) })
            if !hasRemaining {
                out.remove(at: keyIdx)
            }
        }

        var result = out.joined(separator: "\n")
        while result.contains("\n\n\n") {
            result = result.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        result = result.trimmingCharacters(in: .newlines)
        if !result.isEmpty {
            result += "\n"
        }
        return .success(result)
    }

    private func configureHermes(targetBin: String, on: Bool, dryRun: Bool) -> [String: String] {
        let dir = (homeDir as NSString).appendingPathComponent(".hermes")
        let cfgPath = (dir as NSString).appendingPathComponent("config.yaml")
        guard fm.fileExists(atPath: dir) || fm.fileExists(atPath: cfgPath) else {
            return ["agent": "hermes", "status": "skipped", "detail": "not installed"]
        }
        let existing = (try? String(contentsOfFile: cfgPath, encoding: .utf8)) ?? ""
        switch Self.editHermesYAML(existing, targetBin: targetBin, on: on) {
        case .failure(let err):
            return ["agent": "hermes", "status": "refused", "detail": err.message]
        case .success(let updated):
            if updated == existing {
                return ["agent": "hermes", "status": on ? "already_installed" : "absent", "detail": cfgPath]
            }
            if !dryRun, let data = updated.data(using: .utf8) {
                backupFileIfExists(cfgPath)
                do {
                    try atomicWrite(data: data, to: cfgPath, mode: 0o600)
                } catch {
                    return ["agent": "hermes", "status": "error", "detail": error.localizedDescription]
                }
            }
            return ["agent": "hermes", "status": on ? (dryRun ? "would_install" : "installed") : (dryRun ? "would_remove" : "removed"), "detail": cfgPath]
        }
    }

    // MARK: - LaunchAgent (`ProcessType: Standard`)

    public static func launchAgentPlist(targetBin: String, logPath: String) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>\(launchAgentLabel)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(esc(targetBin))</string>
            <string>--daemon</string>
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
          <key>ProcessType</key><string>Standard</string>
          <key>StandardOutPath</key><string>\(esc(logPath))</string>
          <key>StandardErrorPath</key><string>\(esc(logPath))</string>
        </dict>
        </plist>
        """
    }

    private func configureLaunchAgent(targetBin: String, on: Bool, dryRun: Bool, warnings: inout [String]) -> String {
        let plist = launchAgentPlistPath
        let domain = "gui/\(getuid())"
        if !on {
            if fm.fileExists(atPath: plist) {
                if launchdAllowed && isRealHome() && !dryRun {
                    _ = runCommand("/bin/launchctl", ["bootout", "\(domain)/\(Self.launchAgentLabel)"])
                }
                if !dryRun {
                    try? fm.removeItem(atPath: plist)
                }
                return dryRun ? "would_remove" : "removed"
            }
            return "absent"
        }

        let logPath = (dataDir as NSString).appendingPathComponent("daemon.log")
        let content = Self.launchAgentPlist(targetBin: targetBin, logPath: logPath)
        if !dryRun {
            do {
                try atomicWrite(data: Data(content.utf8), to: plist, mode: 0o644)
            } catch {
                warnings.append("LaunchAgent write failed: \(error.localizedDescription)")
                return "error"
            }
            if launchdAllowed && isRealHome() {
                _ = runCommand("/bin/launchctl", ["bootout", "\(domain)/\(Self.launchAgentLabel)"])
                let rc = runCommand("/bin/launchctl", ["bootstrap", domain, plist])
                if rc.exitCode != 0 {
                    warnings.append("launchctl bootstrap failed: \(rc.output)")
                    return "written_not_loaded"
                }
                return "loaded"
            }
            return "written_no_launchd"
        }
        return "would_install"
    }

    // MARK: - Subprocess Helpers

    private func findOnPath(_ binary: String) -> String? {
        var dirs = pathEnv.split(separator: ":").map(String.init)
        dirs.append(contentsOf: [
            (homeDir as NSString).appendingPathComponent(".local/bin"),
            (homeDir as NSString).appendingPathComponent(".claude/local"),
            "/opt/homebrew/bin",
            "/usr/local/bin"
        ])
        for d in dirs {
            let p = (d as NSString).appendingPathComponent(binary)
            if fm.isExecutableFile(atPath: p) {
                return p
            }
        }
        return nil
    }

    private func runCommand(_ exe: String, _ args: [String]) -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (proc.terminationStatus, text)
        } catch {
            return (127, error.localizedDescription)
        }
    }
}

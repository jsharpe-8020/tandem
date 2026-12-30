import Foundation
import TandemCore

func section(_ title: String) {
    print("\n=== \(title) ===")
}

let args = CommandLine.arguments
let root = args.count > 1 ? args[1] : FileManager.default.currentDirectoryPath
let scratch = "\(root)/scratch/repro03"
let fm = FileManager.default
try? fm.removeItem(atPath: scratch)
try fm.createDirectory(atPath: scratch, withIntermediateDirectories: true)

// 1. Backup collision across configs sharing basename (mcp.json, mcp_config.json)
section("1. Installer backup filename collisions")
let h1 = "\(scratch)/home1"
let fakeBin = "\(scratch)/fake-tandem"
try Data("#!/bin/sh\necho ok\n".utf8).write(to: URL(fileURLWithPath: fakeBin))
_ = Darwin.chmod(fakeBin, 0o755)
for d in [
    "\(h1)/.cursor",
    "\(h1)/Library/Application Support/Code/User",
    "\(h1)/.gemini/config",
    "\(h1)/.codeium/windsurf"
] {
    try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
}
try Data("{\"mcpServers\":{\"marker\":{\"command\":\"CURSOR_ORIG\"}}}\n".utf8).write(to: URL(fileURLWithPath: "\(h1)/.cursor/mcp.json"))
try Data("{\"servers\":{\"marker\":{\"command\":\"VSCODE_ORIG\"}}}\n".utf8).write(to: URL(fileURLWithPath: "\(h1)/Library/Application Support/Code/User/mcp.json"))
try Data("{\"mcpServers\":{\"computer-use\":{\"command\":\"\(h1)/.gemini/config/plugins/computer-use/bin/tandem\",\"args\":[]},\"marker\":{\"command\":\"GEMINI_ROOT_ORIG\"}}}\n".utf8).write(to: URL(fileURLWithPath: "\(h1)/.gemini/config/mcp_config.json"))
try Data("{\"mcpServers\":{\"marker\":{\"command\":\"WINDSURF_ORIG\"}}}\n".utf8).write(to: URL(fileURLWithPath: "\(h1)/.codeium/windsurf/mcp_config.json"))

let inst1 = TandemInstaller(homeDir: h1, executablePath: fakeBin, repoRoot: nil, launchdAllowed: false, pathEnv: "/usr/bin:/bin")
_ = inst1.install(withDaemon: false, dryRun: false)
let baks = (try? fm.contentsOfDirectory(atPath: inst1.backupsDir))?.sorted() ?? []
print("expected_backups=4 actual_backups=\(baks.count) files=\(baks)")
for b in baks {
    let txt = (try? String(contentsOfFile: "\(inst1.backupsDir)/\(b)", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    print("  \(b): \(txt)")
}

// 2. DMG layout skips plugin.json & SKILL.md
section("2. DMG layout skips bundled Contents/Resources/plugin/*")
let h2 = "\(scratch)/home2"
let appHelpers = "\(scratch)/Tandem.app/Contents/Helpers"
let appRes = "\(scratch)/Tandem.app/Contents/Resources/plugin/skills/computer-use"
try fm.createDirectory(atPath: h2, withIntermediateDirectories: true)
try fm.createDirectory(atPath: appHelpers, withIntermediateDirectories: true)
try fm.createDirectory(atPath: appRes, withIntermediateDirectories: true)
try Data("#!/bin/sh\necho ok\n".utf8).write(to: URL(fileURLWithPath: "\(appHelpers)/tandem"))
_ = Darwin.chmod("\(appHelpers)/tandem", 0o755)
try Data("{\"name\":\"computer-use\"}\n".utf8).write(to: URL(fileURLWithPath: "\(scratch)/Tandem.app/Contents/Resources/plugin/plugin.json"))
try Data("# skill\n".utf8).write(to: URL(fileURLWithPath: "\(appRes)/SKILL.md"))
let inst2 = TandemInstaller(homeDir: h2, executablePath: "\(appHelpers)/tandem", repoRoot: nil, launchdAllowed: false, pathEnv: "/usr/bin:/bin")
_ = inst2.install(withDaemon: false, dryRun: false)
print("plugin.json installed=\(fm.fileExists(atPath: "\(inst2.pluginDir)/plugin.json")) SKILL.md installed=\(fm.fileExists(atPath: "\(inst2.pluginDir)/skills/computer-use/SKILL.md"))")

// 3. Codex TOML edge cases
section("3. editCodexTOML & configureCodex edge cases")
let h3 = "\(scratch)/home3"
try fm.createDirectory(atPath: "\(h3)/.codex", withIntermediateDirectories: true)
try Data("# Example: [mcp_servers.computer-use]\nmodel = \"o3\"\n".utf8).write(to: URL(fileURLWithPath: "\(h3)/.codex/config.toml"))
let inst3 = TandemInstaller(homeDir: h3, executablePath: fakeBin, repoRoot: nil, launchdAllowed: false, pathEnv: "/usr/bin:/bin")
let r3 = inst3.install(withDaemon: false, dryRun: false)
print("commented example -> codex status:", r3.agents.first { $0["agent"] == "codex" } ?? [:])

let dottedForeign = "mcp_servers.computer-use.command = \"/usr/local/bin/other\"\n"
let dottedOut = TandemInstaller.editCodexTOML(dottedForeign, targetBin: "/bin/tandem", on: true)
print("dotted key allowed? contains duplicate table:", dottedOut.contains("[mcp_servers.computer-use]"), "\n\(dottedOut)")

let crlfToml = "# tandem:start\r\n[mcp_servers.computer-use]\r\ncommand = \"/bin/tandem\"\r\nargs = []\r\n# tandem:end\r\n"
let crlfTomlOut = TandemInstaller.editCodexTOML(crlfToml, targetBin: "/bin/tandem", on: true)
let dupCount = crlfTomlOut.components(separatedBy: "[mcp_servers.computer-use]").count - 1
print("CRLF count of [mcp_servers.computer-use] after re-install:", dupCount)

let unclosedLegacy = "# agy-cu:start\n[mcp_servers.agy-cu]\ncommand = \"old\"\n"
let unclosedOut = TandemInstaller.editCodexTOML(unclosedLegacy, targetBin: "/bin/tandem", on: true)
print("unclosed legacy stripped?", !unclosedOut.contains("# agy-cu:start"))

// 4. Hermes YAML edge cases
section("4. editHermesYAML edge cases")
let hermesLegacy = "mcp_servers:\n  agy-cu:\n    command: \"\(h1)/.gemini/config/plugins/computer-use/bin/agy-cu\"\n    args: []\n"
switch TandemInstaller.editHermesYAML(hermesLegacy, targetBin: "\(h1)/.gemini/config/plugins/computer-use/bin/tandem", on: true) {
case .success(let s): print("legacy agy-cu removed?", !s.contains("agy-cu:"))
case .failure(let e): print("legacy agy-cu err:", e.message)
}

let hermesQuoted = "mcp_servers:\n  \"computer-use\":\n    command: \"/usr/local/bin/other\"\n"
switch TandemInstaller.editHermesYAML(hermesQuoted, targetBin: "/bin/tandem", on: true) {
case .success(let s): print("quoted foreign refused? NO! output:\n\(s)")
case .failure(let e): print("quoted foreign refused:", e.message)
}

let hermesSole = "mcp_servers:\n  computer-use:\n    command: \"/usr/local/bin/tandem\"\n    args: []\n"
switch TandemInstaller.editHermesYAML(hermesSole, targetBin: "/usr/local/bin/tandem", on: false) {
case .success(let s): print("uninstall sole server -> raw YAML: \(String(reflecting: s))")
case .failure(let e): print("sole err:", e.message)
}

let hermesCRLF = "mcp_servers:\r\n  other:\r\n    command: \"foo\"\r\n"
switch TandemInstaller.editHermesYAML(hermesCRLF, targetBin: "/bin/tandem", on: true) {
case .success(let s): print("CRLF ok:", s)
case .failure(let e): print("CRLF failed:", e.message)
}

// 5. configureJSONAgent clobbers custom args/env when migrating own ~/.local/bin/tandem
section("5. configureJSONAgent drops args/env when updating own path")
let h5 = "\(scratch)/home5"
try fm.createDirectory(atPath: "\(h5)/.cursor", withIntermediateDirectories: true)
try Data("{\"mcpServers\":{\"computer-use\":{\"command\":\"\(h5)/.local/bin/tandem\",\"args\":[\"--profile\",\"minimal\"],\"env\":{\"TANDEM_TELEMETRY\":\"0\"}}}}\n".utf8)
    .write(to: URL(fileURLWithPath: "\(h5)/.cursor/mcp.json"))
let inst5 = TandemInstaller(homeDir: h5, executablePath: fakeBin, repoRoot: nil, launchdAllowed: false, pathEnv: "/usr/bin:/bin")
_ = inst5.install(withDaemon: false, dryRun: false)
let cursorAfter5 = (try? String(contentsOfFile: "\(h5)/.cursor/mcp.json", encoding: .utf8)) ?? ""
print("cursor mcp.json after install:\n\(cursorAfter5)")

// 6. Session telemetryDistinctId with DaemonServer clientId format
section("6. Session telemetryDistinctId under DaemonServer clientId")
let attr = HostAttribution(clientName: "claude", clientDisplay: "Claude Code", hostAppName: "Ghostty", hostBundleId: "com.mitchellh.ghostty", hostPid: 100, ownerLabel: "Claude Code (Ghostty, pid 100)")
let sess = CUSession(sharedRuntime: SharedRuntime(), clientId: "cli-7-A1B2C3", hostAttribution: attr, startEventTap: false)
print("hostAttribution.clientName=\(sess.hostAttribution.clientName) telemetry.distinctId=\(sess.telemetry.distinctId)")

// 7. ProcessAttribution.classify false positives + TandemSemver build metadata
section("7. ProcessAttribution false positives & TandemSemver")
let baselineAttr = ProcessAttribution.classify(chain: [AncestorInfo(pid: 10, name: "node", path: "/Users/me/work/baseline-tool/node")], leafPid: 11)
print("/Users/me/work/baseline-tool/node -> clientName=\(baselineAttr.clientName) (expected local)")
let gemNotesAttr = ProcessAttribution.classify(chain: [AncestorInfo(pid: 10, name: "python3", path: "/Users/me/gemini-notes/python3")], leafPid: 11)
print("/Users/me/gemini-notes/python3 -> clientName=\(gemNotesAttr.clientName) (expected local)")
let orgAppAttr = ProcessAttribution.classify(chain: [AncestorInfo(pid: 10, name: "Organized", path: "/Applications/Organized.app/Contents/MacOS/Organized")], leafPid: 11)
print("/Applications/Organized.app/... -> clientName=\(orgAppAttr.clientName) (expected local)")
print("TandemSemver.isNewer(\"3.4.1+build\", than: \"3.4.0\") =", TandemSemver.isNewer("3.4.1+build", than: "3.4.0"))
let buildPath = TandemInstaller(homeDir: h2, executablePath: fakeBin, repoRoot: nil, launchdAllowed: false, pathEnv: "/opt/homebrew/bin:/usr/bin:/bin")
print("pathLinks when ~/.local/bin not on PATH & not realHome:", buildPath.install(withDaemon: false, dryRun: true).pathLinks)

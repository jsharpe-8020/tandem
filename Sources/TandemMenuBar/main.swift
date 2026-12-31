import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TandemCore

/// Quiet native macOS menu bar companion for Tandem (zero main window, zero notifications).
/// Shows daemon status, active window/tab leases, 1-click exact-call approvals, conservative
/// net savings, Doctor TCC checks, and an opt-in GitHub Releases updater.
final class TandemMenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let updater = TandemUpdater()
    private let refreshQueue = DispatchQueue(label: "com.8020lab.tandem.menubar.refresh", qos: .utility)
    private var refreshInFlight = false
    private var refreshPending = false
    private var refreshTimer: Timer?
    private var daemonProcess: Process?
    private var lastStatus: [String: Any]?
    private var lastApprovals: [[String: Any]] = []
    private var lastNetSavings: [String: Any] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updater.onChange = { [weak self] in
            self?.updateStatusIcon()
            self?.rebuildMenu()
        }

        refreshState()
        // Pond principle: never poll faster than 60s when idle.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.refreshState()
        }
        updater.check(byHand: false)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshState()
    }

    private func daemonBinaryPath() -> String {
        let bundleHelper = (Bundle.main.bundlePath as NSString).appendingPathComponent("Contents/Helpers/tandem")
        if FileManager.default.isExecutableFile(atPath: bundleHelper) {
            return bundleHelper
        }
        let installed = TandemInstaller().installedBinPath
        if FileManager.default.isExecutableFile(atPath: installed) {
            return installed
        }
        let sibling = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("tandem").path
        return sibling
    }

    private func refreshState() {
        if refreshInFlight {
            refreshPending = true
            return
        }
        refreshInFlight = true
        refreshPending = false
        refreshQueue.async { [weak self] in
            let status = DaemonClient.sendControl(["tandem_control": "status"], timeoutSec: 0.6)
            let approvals: [[String: Any]]
            if let appList = status?["approvals"] as? [[String: Any]] {
                approvals = appList
            } else {
                approvals = ExactApprovalStore().listPending().map { $0.toDict() }
            }
            let netSavings: [String: Any]
            if let ns = status?["net_savings"] as? [String: Any] {
                netSavings = ns
            } else {
                netSavings = TelemetryStore.computeNetSavings()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastStatus = status
                self.lastApprovals = approvals
                self.lastNetSavings = netSavings
                self.updateStatusIcon()
                self.rebuildMenu()
                self.refreshInFlight = false
                if self.refreshPending {
                    self.refreshPending = false
                    self.refreshState()
                }
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let hasBadge = !lastApprovals.isEmpty || updater.available != nil
        if let img = NSImage(systemSymbolName: "rectangle.connected.to.line.below", accessibilityDescription: "Tandem") {
            img.isTemplate = true
            button.image = img
        }
        button.title = hasBadge ? " •" : ""
        if !lastApprovals.isEmpty {
            button.toolTip = "Tandem: \(lastApprovals.count) pending approval(s)"
        } else if let avail = updater.available {
            button.toolTip = "Tandem \(avail.version) available"
        } else {
            button.toolTip = "Tandem v\(MCPServer.serverVersion)"
        }
    }

    private func formatSavingsLine(_ label: String, _ w: [String: Any]?) -> String? {
        guard let w else { return nil }
        let netSec = (w["net_seconds"] as? NSNumber)?.doubleValue ?? 0
        let netTok = (w["net_tokens"] as? NSNumber)?.intValue ?? 0
        let calls = (w["calls"] as? Int) ?? 0
        let secSign = netSec >= 0 ? "+" : ""
        let tokSign = netTok >= 0 ? "+" : ""
        let secStr = abs(netSec) >= 60 ? String(format: "%@%.1fm", secSign, netSec / 60.0) : String(format: "%@%.1fs", secSign, netSec)
        let tokStr = abs(netTok) >= 1000 ? String(format: "%@%.1fk", tokSign, Double(netTok) / 1000.0) : "\(tokSign)\(netTok)"
        return "\(label): \(secStr), \(tokStr) tok (n=\(calls))"
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let headerTitle: String
        let daemonRunning = (lastStatus?["ok"] as? Bool) == true
        if daemonRunning {
            let clients = (lastStatus?["connected_clients"] as? Int) ?? 0
            headerTitle = "Tandem v\(MCPServer.serverVersion) · Daemon running (\(clients) client\(clients == 1 ? "" : "s"))"
        } else {
            headerTitle = "Tandem v\(MCPServer.serverVersion) · Stdio mode (daemon idle)"
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        // Pending Exact-Call Approvals
        menu.addItem(.separator())
        if lastApprovals.isEmpty {
            let none = NSMenuItem(title: "Approvals: none pending", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let hdr = NSMenuItem(title: "Pending Approvals (\(lastApprovals.count))", action: nil, keyEquivalent: "")
            hdr.isEnabled = false
            menu.addItem(hdr)
            for rec in lastApprovals {
                let id = (rec["approval_id"] as? String) ?? ""
                let tool = (rec["tool"] as? String) ?? "unknown"
                let approved = (rec["approved"] as? Bool) == true
                let label = approved ? "✓ \(tool) (\(id.prefix(10))…)" : "Review: \(tool) (\(id.prefix(10))…)"
                let item = NSMenuItem(title: label, action: #selector(handleApprovalClick(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = rec
                menu.addItem(item)
            }
        }

        // Active Resource Leases
        menu.addItem(.separator())
        let leases = (lastStatus?["leases"] as? [String: Any]) ?? [:]
        let winOwners = (leases["window_owners"] as? [String: String]) ?? [:]
        let tabOwners = (leases["tab_owners"] as? [String: String]) ?? [:]
        if winOwners.isEmpty && tabOwners.isEmpty {
            let none = NSMenuItem(title: "Leases: none active", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let hdr = NSMenuItem(title: "Active Leases (\(winOwners.count + tabOwners.count))", action: nil, keyEquivalent: "")
            hdr.isEnabled = false
            menu.addItem(hdr)
            for (wid, owner) in winOwners.sorted(by: { $0.key < $1.key }) {
                let item = NSMenuItem(title: "  Window #\(wid) — \(owner)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            for (tid, owner) in tabOwners.sorted(by: { $0.key < $1.key }) {
                let item = NSMenuItem(title: "  Tab #\(tid) — \(owner)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            let relItem = NSMenuItem(title: "Release All Leases", action: #selector(handleReleaseAll), keyEquivalent: "")
            relItem.target = self
            menu.addItem(relItem)
        }

        // Net Savings (Conservative)
        menu.addItem(.separator())
        let savHdr = NSMenuItem(title: "Net Savings (conservative)", action: nil, keyEquivalent: "")
        savHdr.isEnabled = false
        menu.addItem(savHdr)
        for (lbl, key) in [("Today", "day"), ("7d", "week"), ("30d", "month")] {
            if let text = formatSavingsLine("  \(lbl)", lastNetSavings[key] as? [String: Any]) {
                let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        // Actions
        menu.addItem(.separator())
        let dashItem = NSMenuItem(title: "Open Dashboard…", action: #selector(handleOpenDashboard), keyEquivalent: "d")
        dashItem.target = self
        menu.addItem(dashItem)

        let docItem = NSMenuItem(title: "Run Doctor…", action: #selector(handleRunDoctor), keyEquivalent: "")
        docItem.target = self
        menu.addItem(docItem)

        if daemonRunning {
            let stopItem = NSMenuItem(title: "Stop Resident Daemon", action: #selector(handleStopDaemon), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
        } else {
            let startItem = NSMenuItem(title: "Start Resident Daemon", action: #selector(handleStartDaemon), keyEquivalent: "")
            startItem.target = self
            menu.addItem(startItem)
        }

        if let avail = updater.available {
            let upd = NSMenuItem(title: "Update to Tandem \(avail.version)…", action: #selector(handleOfferUpdate), keyEquivalent: "")
            upd.target = self
            menu.addItem(upd)
        } else {
            let chk = NSMenuItem(title: "Check for Updates…", action: #selector(handleCheckUpdates), keyEquivalent: "")
            chk.target = self
            menu.addItem(chk)
        }

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Tandem Menu Bar", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleApprovalClick(_ sender: NSMenuItem) {
        guard let rec = sender.representedObject as? [String: Any],
              let id = rec["approval_id"] as? String else { return }
        let tool = (rec["tool"] as? String) ?? "unknown"
        let reason = (rec["reason"] as? String) ?? ""
        let preview = (rec["preview"] as? String) ?? ""
        let binding = (rec["state_binding"] as? String) ?? ""

        let alert = NSAlert()
        alert.messageText = "Approve exact Tandem call?"
        alert.informativeText = """
        ID: \(id)
        Tool: \(tool)
        Reason: \(reason)
        Preview: \(preview)
        State binding: \(binding)
        """
        alert.addButton(withTitle: "Approve")
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if DaemonClient.sendControl(["tandem_control": "approve", "approval_id": id]) == nil {
                _ = try? ExactApprovalStore().approve(id: id)
            }
        case .alertSecondButtonReturn:
            if DaemonClient.sendControl(["tandem_control": "deny", "approval_id": id]) == nil {
                _ = try? ExactApprovalStore().deny(id: id)
            }
        default:
            break
        }
        refreshState()
    }

    @objc private func handleReleaseAll() {
        _ = DaemonClient.sendControl(["tandem_control": "release_all"])
        refreshState()
    }

    @objc private func handleOpenDashboard() {
        let bin = daemonBinaryPath()
        let dashPath = (TelemetryStore.defaultRootDir as NSString).appendingPathComponent("dashboard.html")
        if FileManager.default.isExecutableFile(atPath: bin) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["--cli", "dashboard", "--open"]
            try? p.run()
        } else if FileManager.default.fileExists(atPath: dashPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: dashPath))
        }
    }

    @objc private func handleRunDoctor() {
        let axOk = AXIsProcessTrusted()
        let screenOk = CGPreflightScreenCaptureAccess()
        let inputOk = CGPreflightListenEventAccess()
        let host = ProcessAttribution.current()
        let alert = NSAlert()
        alert.messageText = (axOk && screenOk) ? "Tandem Doctor: Ready" : "Tandem Doctor: Permissions Needed"
        alert.informativeText = """
        Host: \(host.ownerLabel)
        Accessibility: \(axOk ? "granted" : "missing") (reach: \(AXEngine.trustReach().rawValue))
        Screen Recording: \(screenOk ? "granted" : "missing")
        Input Monitoring: \(inputOk ? "granted" : "missing")
        """
        alert.addButton(withTitle: "OK")
        if !axOk || !screenOk {
            alert.addButton(withTitle: "Open Privacy Settings")
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            let urlStr = !axOk
                ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            if let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func handleStartDaemon() {
        let bin = daemonBinaryPath()
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            TandemUpdater.tell(title: "Tandem binary not found", body: "Expected \(bin).")
            return
        }
        try? DaemonClient.ensureDaemonRunning(executablePath: bin, timeoutSec: 2.5)
        refreshState()
    }

    @objc private func handleStopDaemon() {
        if let pid = lastStatus?["pid"] as? Int, pid > 1 {
            kill(pid_t(pid), SIGTERM)
        } else if let p = daemonProcess, p.isRunning {
            p.terminate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.refreshState()
        }
    }

    @objc private func handleOfferUpdate() {
        if let avail = updater.available {
            updater.offerUpdate(avail)
        }
    }

    @objc private func handleCheckUpdates() {
        updater.check(byHand: true)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = TandemMenuBarApp()
app.delegate = delegate
app.run()

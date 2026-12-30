import AppKit
import Foundation
import TandemCore

/// Opt-in GitHub Releases update checker for the Tandem menu bar companion.
/// Never downloads or replaces files without an explicit user click on "Update".
final class TandemUpdater {
    struct ReleaseInfo {
        let version: String
        let tag: String
        let notes: String
        let htmlURL: String
    }

    static let repo = "jsharpe-8020/tandem"
    static let skipKey = "tandem.skip_update_version"

    var available: ReleaseInfo?
    var onChange: (() -> Void)?

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? MCPServer.serverVersion
    }

    func check(byHand: Bool) {
        if !byHand && ProcessInfo.processInfo.environment["TANDEM_NO_UPDATE_CHECK"] == "1" {
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = Self.fetchLatest()
            DispatchQueue.main.async {
                self.finish(result, byHand: byHand)
            }
        }
    }

    private func finish(_ result: Result<ReleaseInfo, Error>, byHand: Bool) {
        switch result {
        case .success(let info) where TandemSemver.isNewer(info.version, than: currentVersion):
            let skipped = UserDefaults.standard.string(forKey: Self.skipKey) == info.version
            available = (skipped && !byHand) ? nil : info
            onChange?()
            if byHand { offerUpdate(info) }
        case .success:
            available = nil
            onChange?()
            if byHand {
                Self.tell(title: "Tandem is up to date", body: "You are running Tandem \(currentVersion).")
            }
        case .failure(let err):
            if byHand {
                Self.tell(title: "Could not check GitHub Releases", body: err.localizedDescription)
            }
        }
    }

    func offerUpdate(_ info: ReleaseInfo) {
        let alert = NSAlert()
        alert.messageText = "Tandem \(info.version) is available"
        let firstPara = info.notes
            .components(separatedBy: "\n\n")
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("**Install:**") }) ?? ""
        alert.informativeText = (firstPara.isEmpty ? "" : "\(firstPara.trimmingCharacters(in: .whitespacesAndNewlines))\n\n")
            + "You have Tandem \(currentVersion). Updating replaces Tandem.app while preserving your telemetry and policy files."
        alert.addButton(withTitle: "Open Release Page")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let url = URL(string: info.htmlURL), url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(info.version, forKey: Self.skipKey)
            available = nil
            onChange?()
        default:
            break
        }
    }

    private static func fetchLatest() -> Result<ReleaseInfo, Error> {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            return .failure(URLError(.badURL))
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var out: Result<ReleaseInfo, Error> = .failure(URLError(.badServerResponse))
        URLSession.shared.dataTask(with: req) { data, _, error in
            defer { sem.signal() }
            if let error { out = .failure(error); return }
            guard let data,
                  let obj = JSONCodec.parseObject(data),
                  let tag = obj["tag_name"] as? String else { return }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let htmlURL = (obj["html_url"] as? String) ?? "https://github.com/\(repo)/releases/latest"
            out = .success(ReleaseInfo(version: version, tag: tag, notes: (obj["body"] as? String) ?? "", htmlURL: htmlURL))
        }.resume()
        sem.wait()
        return out
    }

    static func tell(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

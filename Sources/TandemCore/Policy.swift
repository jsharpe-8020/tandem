import AppKit
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func agy_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

/// Policy decision tier for scoped rules (inspired by `google-gemini/gemini-cli`).
public enum PolicyDecision: String, Codable, Sendable {
    case allow
    case ask
    case deny
}

/// Optional rule scoping `allow` / `ask` / `deny` by bundle ID, domain, action, or risk tier.
/// Immutable hard-denylist blocks ALWAYS supersede any `allow` rule.
public struct PolicyRule: Codable, Sendable {
    public var bundleId: String?
    public var domain: String?
    public var action: String?
    public var riskTier: String?
    public var decision: PolicyDecision
    public var reason: String?

    public init(
        bundleId: String? = nil,
        domain: String? = nil,
        action: String? = nil,
        riskTier: String? = nil,
        decision: PolicyDecision,
        reason: String? = nil
    ) {
        self.bundleId = bundleId
        self.domain = domain
        self.action = action
        self.riskTier = riskTier
        self.decision = decision
        self.reason = reason
    }
}

/// Environment lookup preferring `TANDEM_*` with automatic fallback to legacy `AGY_CU_*`.
public enum TandemEnv {
    public static func get(_ key: String, legacy: String) -> String? {
        ProcessInfo.processInfo.environment[key] ?? ProcessInfo.processInfo.environment[legacy]
    }
}

/// User-optional policy file loaded from `~/.config/tandem/policy.json` (fallback: `~/.config/agy-cu/policy.json`).
public struct UserPolicyConfig: Codable, Sendable {
    public var allowedBundleIds: [String]?
    public var extraDeniedBundleIds: [String]?
    public var rules: [PolicyRule]?

    public init(allowedBundleIds: [String]? = nil, extraDeniedBundleIds: [String]? = nil, rules: [PolicyRule]? = nil) {
        self.allowedBundleIds = allowedBundleIds
        self.extraDeniedBundleIds = extraDeniedBundleIds
        self.rules = rules
    }
}

/// Non-overridable safety policy enforced before every target lookup, observation, and actuation.
public final class SecurityPolicy: @unchecked Sendable {
    public static let defaultPolicyPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/tandem/policy.json")
    public static let legacyPolicyPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/agy-cu/policy.json")

    /// Host & terminal subset of `hardDeniedBundleIds` (blocked to prevent self-control and shell escape).
    private static let hostOrTerminalBundleIds: Set<String> = [
        "com.superlogical.rex",
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.apple.screensharing"
    ]

    /// Hard-denied bundle IDs (cannot be overridden by policy.json or model arguments).
    public static let hardDeniedBundleIds: Set<String> = [
        // Host & terminals (prevents self-modification / shell escape)
        "com.superlogical.rex",
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.apple.screensharing",
        // Automation & scripting hosts
        "com.apple.scripteditor2",
        "com.apple.automator",
        "com.apple.shortcuts",
        "com.apple.shortcuts.events",
        // Credential vaults & system auth
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.lastpass",
        "org.keepassxc.keepassxc",
        "com.dashlane.dashlanephonefinal",
        "com.dashlane.dashlane",
        "in.sinew.enpass-desktop",
        "com.nordpass.macos.nordpass",
        "me.proton.pass.electron",
        "com.callpod.keeperpasswordmanager.mac",
        "com.apple.systempreferences",
        "com.apple.systemsettings",
        "com.apple.loginwindow",
        "com.apple.securityagent",
        "com.apple.coreservices.uiagent",
        // Communication apps
        "com.apple.mail",
        "com.apple.mobilesms"
    ]

    /// Hard-denied executable names/paths (lowercase basenames or path fragments).
    public static let hardDeniedExecutableTokens: [String] = [
        "/rex.app/",
        "/antigravity.app/",
        "/claude.app/",
        "/terminal.app/",
        "/iterm.app/",
        "/warp.app/",
        "/ghostty.app/",
        "/alacritty.app/",
        "/kitty.app/",
        "/wezterm.app/",
        "/hyper.app/",
        "/tabby.app/",
        "/screen sharing.app/",
        "/script editor.app/",
        "/automator.app/",
        "/shortcuts.app/",
        "/keychain access.app/",
        "/passwords.app/",
        "/1password",
        "/bitwarden",
        "/dashlane",
        "/enpass",
        "/nordpass",
        "/proton pass",
        "/keeper",
        "/system settings.app/",
        "/system preferences.app/",
        "/mail.app/",
        "/messages.app/",
        "securityagent",
        "loginwindow"
    ]

    public let userConfig: UserPolicyConfig
    public let policyPath: String
    public let policyLoadError: String?
    private let rulesLock = NSLock()
    private var sessionRules: [PolicyRule] = []

    public func addSessionRule(_ rule: PolicyRule) {
        rulesLock.lock()
        sessionRules.append(rule)
        rulesLock.unlock()
    }

    public func clearSessionRules() {
        rulesLock.lock()
        sessionRules.removeAll()
        rulesLock.unlock()
    }

    private static func normalizeDomain(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    /// Evaluate tiered policy rules (`deny` > `ask` > `allow`) with immutable hard-denylist precedence.
    public func evaluateRule(
        bundleId: String? = nil,
        domain: String? = nil,
        action: String? = nil,
        riskTier: String? = nil
    ) -> (decision: PolicyDecision, reason: String?) {
        // Fail closed when the user policy file failed to parse.
        if let loadErr = policyLoadError {
            return (.deny, loadErr)
        }
        // Hard denylist ALWAYS wins over any rule.
        if let bid = bundleId,
           let denied = deniedReason(pid: 0, bundleId: bid, appName: nil, executablePath: nil, checkAncestry: false) {
            return (.deny, denied)
        }
        rulesLock.lock()
        let combined = (userConfig.rules ?? []) + sessionRules
        rulesLock.unlock()

        func matches(_ rule: PolicyRule) -> Bool {
            if let rb = rule.bundleId?.lowercased(), !rb.isEmpty {
                guard let bid = bundleId?.lowercased(), bid == rb || bid.hasPrefix(rb + ".") else { return false }
            }
            if let rawRD = rule.domain, !rawRD.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let rd = Self.normalizeDomain(rawRD)
                guard !rd.isEmpty, let rawD = domain else { return false }
                let d = Self.normalizeDomain(rawD)
                guard !d.isEmpty, d == rd || d.hasSuffix("." + rd) else { return false }
            }
            if let ra = rule.action?.lowercased(), !ra.isEmpty {
                guard let a = action?.lowercased(), a == ra else { return false }
            }
            if let rt = rule.riskTier?.lowercased(), !rt.isEmpty {
                guard let t = riskTier?.lowercased(), t == rt else { return false }
            }
            return true
        }

        let matched = combined.filter(matches)
        if let denyRule = matched.first(where: { $0.decision == .deny }) {
            return (.deny, denyRule.reason ?? "Blocked by policy rule.")
        }
        if let askRule = matched.first(where: { $0.decision == .ask }) {
            return (.ask, askRule.reason ?? "Confirmation required by policy rule.")
        }
        if let allowRule = matched.first(where: { $0.decision == .allow }) {
            return (.allow, allowRule.reason)
        }
        return (.allow, nil)
    }

    public init(policyPath: String = SecurityPolicy.defaultPolicyPath) {
        let fm = FileManager.default
        var st = stat()
        let primaryEntryExists = (Darwin.lstat(policyPath, &st) == 0)
        let resolvedPath: String
        if policyPath == SecurityPolicy.defaultPolicyPath,
           !primaryEntryExists,
           fm.fileExists(atPath: SecurityPolicy.legacyPolicyPath) {
            resolvedPath = SecurityPolicy.legacyPolicyPath
        } else {
            resolvedPath = policyPath
        }
        self.policyPath = resolvedPath
        var resolvedStat = stat()
        let resolvedEntryExists = (Darwin.lstat(resolvedPath, &resolvedStat) == 0)
        if resolvedEntryExists {
            if fm.fileExists(atPath: resolvedPath),
               let data = fm.contents(atPath: resolvedPath),
               let parsed = try? JSONDecoder().decode(UserPolicyConfig.self, from: data) {
                self.userConfig = parsed
                self.policyLoadError = nil
            } else {
                // Fail-closed: malformed policy.json or dangling symlink must never fall back to wide-open policy!
                self.userConfig = UserPolicyConfig(allowedBundleIds: [])
                self.policyLoadError = "Failed to parse policy file at '\(resolvedPath)'. Failing closed until repaired."
                fputs("[tandem] SECURITY: \(self.policyLoadError ?? "")\n", stderr)
            }
        } else {
            self.userConfig = UserPolicyConfig()
            self.policyLoadError = nil
        }
    }

    public init(config: UserPolicyConfig) {
        self.policyPath = SecurityPolicy.defaultPolicyPath
        self.userConfig = config
        self.policyLoadError = nil
    }

    /// Resolve executable path for a PID using `proc_pidpath`.
    public static func executablePath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = agy_proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    /// Resolve parent PID via `sysctl` `kinfo_proc`.
    public static func parentPID(of pid: pid_t) -> pid_t? {
        guard pid > 1 else { return nil }
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, 4, &kp, &size, nil, 0)
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else { return nil }
        let ppid = kp.kp_eproc.e_ppid
        return ppid > 0 && ppid != pid ? ppid : nil
    }

    /// Collect ancestor PIDs (up to `maxDepth`) to block child processes spawned by a denied host.
    public static func processAncestry(pid: pid_t, maxDepth: Int = 6) -> [(pid: pid_t, path: String?)] {
        var result: [(pid: pid_t, path: String?)] = []
        var cur = pid
        var seen: Set<pid_t> = []
        for _ in 0..<maxDepth {
            guard cur > 1, !seen.contains(cur) else { break }
            seen.insert(cur)
            result.append((cur, executablePath(for: cur)))
            guard let ppid = parentPID(of: cur) else { break }
            cur = ppid
        }
        return result
    }

    /// Returns a human-readable denial reason if the app/process or any of its ancestors is hard-denied.
    public func deniedReason(
        pid: pid_t,
        bundleId: String?,
        appName: String?,
        executablePath: String?,
        checkAncestry: Bool = true
    ) -> String? {
        let lowerBundle = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerBundle.isEmpty {
            if SecurityPolicy.hardDeniedBundleIds.contains(lowerBundle) {
                if SecurityPolicy.hostOrTerminalBundleIds.contains(lowerBundle) {
                    return "Bundle '\(bundleId ?? lowerBundle)' is a host/terminal app on the immutable hard denylist (blocked to prevent self-control and shell escape)."
                }
                return "Bundle '\(bundleId ?? lowerBundle)' is on the immutable hard denylist."
            }
            if lowerBundle.hasPrefix("com.1password.") || lowerBundle.hasPrefix("com.agilebits.") || lowerBundle.hasPrefix("com.bitwarden.") {
                return "Credential manager bundle '\(bundleId ?? lowerBundle)' is hard-denied."
            }
            if let extra = userConfig.extraDeniedBundleIds?.map({ $0.lowercased() }), extra.contains(lowerBundle) {
                return "Bundle '\(bundleId ?? lowerBundle)' is denied by policy.json."
            }
        }

        if let exe = executablePath?.lowercased(), !exe.isEmpty {
            let base = URL(fileURLWithPath: exe).lastPathComponent
            if base == "tandem" || base == "tandem-tests" || base == "agy-cu" || base == "agy-cu-tests" {
                return "Executable '\(base)' is the agent server itself and is hard-denied."
            }
            for token in SecurityPolicy.hardDeniedExecutableTokens {
                if exe.contains(token) {
                    return "Executable path '\(executablePath ?? exe)' matches hard-denied pattern '\(token)'."
                }
            }
        }

        if let name = appName?.lowercased(), !name.isEmpty {
            let deniedNameTokens = [
                "keychain access", "passwords", "1password", "bitwarden",
                "dashlane", "enpass", "nordpass", "proton pass", "keepass",
                "script editor", "automator", "shortcuts",
                "terminal", "iterm", "ghostty", "warp", "alacritty", "kitty", "wezterm", "hyper", "tabby",
                "system settings", "system preferences", "screen sharing",
                "antigravity", "claude"
            ]
            if name == "rex" || name.hasPrefix("rex ") || deniedNameTokens.contains(where: { name.contains($0) }) {
                return "Application name '\(appName ?? name)' is on the hard denylist."
            }
        }

        if checkAncestry && pid > 0 {
            // Allow legitimately signed non-denied GUI apps (e.g. Google Chrome launched from Terminal with debugging flags)
            // while still blocking helpers/subprocesses running inside a denied `.app` bundle.
            let targetExeLower = (executablePath ?? "").lowercased()
            let targetBundleLower = (bundleId ?? "").lowercased()
            let targetLivesOutsideDeniedAppBundle: Bool = {
                guard !targetExeLower.isEmpty && !targetBundleLower.isEmpty else { return false }
                let insideDeniedBundle = SecurityPolicy.hardDeniedExecutableTokens.contains { token in
                    targetExeLower.contains(token)
                }
                return !insideDeniedBundle && targetExeLower.contains(".app/")
            }()
            if !targetLivesOutsideDeniedAppBundle {
                let chain = SecurityPolicy.processAncestry(pid: pid, maxDepth: 6)
                for (ancPid, ancPath) in chain.dropFirst() {
                    if let p = ancPath?.lowercased() {
                        for token in SecurityPolicy.hardDeniedExecutableTokens {
                            if p.contains(token) {
                                return "Process \(pid) descends from denied ancestor pid \(ancPid) (\(ancPath ?? ""))."
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    /// Check both hard denylist AND optional user allowlist.
    public func authorizeApp(
        pid: pid_t,
        bundleId: String?,
        appName: String?,
        executablePath: String?,
        checkAncestry: Bool = true
    ) -> Result<Void, CUError> {
        if let loadErr = policyLoadError {
            return .failure(CUError(.deniedApp, loadErr))
        }

        if (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
           (executablePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(CUError(.deniedApp, "Cannot verify identity of app with both empty bundle_id and nil executablePath."))
        }

        if let reason = deniedReason(
            pid: pid,
            bundleId: bundleId,
            appName: appName,
            executablePath: executablePath,
            checkAncestry: checkAncestry
        ) {
            return .failure(CUError(.deniedApp, reason, details: [
                "bundle_id": bundleId ?? "",
                "app_name": appName ?? "",
                "pid": Int(pid)
            ]))
        }

        if let allowed = userConfig.allowedBundleIds {
            let lowerAllowed = Set(allowed.map { $0.lowercased() })
            let lowerBundle = (bundleId ?? "").lowercased()
            if lowerAllowed.isEmpty || lowerBundle.isEmpty || !lowerAllowed.contains(lowerBundle) {
                return .failure(CUError(
                    .deniedApp,
                    lowerAllowed.isEmpty
                        ? "policy.json defines an empty allowedBundleIds list; denying all apps."
                        : "Bundle '\(bundleId ?? "unknown")' is not in policy.json allowedBundleIds.",
                    details: ["bundle_id": bundleId ?? "", "allowed_bundle_ids": allowed]
                ))
            }
        }

        return .success(())
    }

    /// Detect password, OTP, CVV, or secure input fields that must never be typed into or exposed in captures.
    public static func isSecretElement(
        role: String?,
        subrole: String?,
        title: String?,
        description: String?,
        placeholder: String?,
        identifier: String? = nil,
        help: String? = nil
    ) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let combined = [title, description, placeholder, identifier, help]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }

        let secretPatterns = [
            "password", "passcode", "passphrase", "pin code", "enter pin", "secret pin",
            "one-time code", "verification code", "2fa", "two-factor", "totp", "mfa",
            "authenticator", "auth code", "otp", "cvv", "cvc", "security code",
            "card number", "iban", "routing number", "account number", "expiry",
            "ssn", "social security", "secret key", "api key", "private key",
            "seed phrase", "recovery phrase", "credential", "access token"
        ]
        if secretPatterns.contains(where: { combined.contains($0) }) {
            return true
        }
        let words = Set(combined.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return words.contains("pin") || words.contains("token") || words.contains("secret")
    }

    /// Canonical list of sensitive Chrome URL/title substrings shared with AppleScript prechecks (single source of truth).
    public static let chromeSensitiveSignals: [String] = [
        "accounts.google",
        "passwords.google",
        "chrome://settings/passwords",
        "chrome://password-manager",
        "edge://wallet",
        "about:logins",
        "chrome-extension://nngceckbapebfimnlniiiahkandclblb",
        "apple.com/passwords",
        "1password",
        "bitwarden",
        "vault.bitwarden.com",
        "vault.bitwarden.eu",
        "pass.proton.me",
        "app.nordpass.com",
        "online.roboform.com",
        "vault.zoho.com",
        "vaultwarden",
        "keeper vault",
        "google password manager",
        "lastpass",
        "dashlane",
        "keychain",
        "tandem/policy.json",
        "agy-cu/policy.json",
        ".credentials.json",
        ".aws/credentials",
        ".env",
        "id_rsa",
        "verify you are human",
        "i am not a robot",
        "recaptcha",
        "hcaptcha",
        "cloudflare turnstile",
        "just a moment...",
        "checking your browser before accessing",
        "security challenge",
        "bot challenge",
        "online banking",
        "/checkout",
        "/payment"
    ]

    /// Returns the vendor token (`"1password"` or `"bitwarden"`) when `url` explicitly points to a
    /// public marketing/docs host (never a vault or passwords path), or `nil` otherwise.
    public static func publicPasswordManagerVendor(_ url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              var host = comps.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let lowerPath = comps.path.lowercased()
        if lowerPath.contains("/vault") || lowerPath.contains("/passwords") || (comps.fragment?.lowercased().contains("vault") == true) {
            return nil
        }
        let onePasswordPublic: Set<String> = ["www", "support", "blog", "developer", "releases", "status"]
        for suffix in [".1password.com", ".1password.eu", ".1password.ca"] where host.hasSuffix(suffix) {
            let sub = String(host.dropLast(suffix.count))
            if onePasswordPublic.contains(sub) {
                return "1password"
            }
        }
        let bitwardenPublic: Set<String> = [
            "www.bitwarden.com", "bitwarden.com",
            "support.bitwarden.com", "blog.bitwarden.com", "docs.bitwarden.com"
        ]
        if bitwardenPublic.contains(host) {
            return "bitwarden"
        }
        return nil
    }

    /// True when a browser URL explicitly points to a public password-manager marketing/docs host
    /// (never a vault or passwords path).
    public static func isPublicPasswordManagerMarketingURL(_ url: String) -> Bool {
        publicPasswordManagerVendor(url) != nil
    }

    private static let vaultHostSignals: Set<String> = [
        "vault.bitwarden.com",
        "vault.bitwarden.eu",
        "pass.proton.me",
        "app.nordpass.com",
        "app.dashlane.com",
        "online.roboform.com",
        "vault.zoho.com"
    ]

    /// Detect sensitive browser/app windows (password managers, anti-bot CAPTCHAs, policy/credential files).
    public static func sensitiveWindowReason(title: String?, url: String?) -> String? {
        let lowerTitle = title?.lowercased() ?? ""
        let lowerUrl = url?.lowercased() ?? ""
        let combined = [title, url]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return nil }

        let publicPMVendor = !lowerUrl.isEmpty ? publicPasswordManagerVendor(lowerUrl) : nil

        if !lowerUrl.isEmpty,
           let comps = URLComponents(string: lowerUrl.contains("://") ? lowerUrl : "https://" + lowerUrl),
           var host = comps.host?.lowercased(), !host.isEmpty {
            while host.hasSuffix(".") { host.removeLast() }
            if vaultHostSignals.contains(host) || vaultHostSignals.contains(where: { host.hasSuffix("." + $0) }) {
                return "Window exposes password/credential manager ('\(host)')."
            }
            let normalizedHostPath = (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + comps.path.lowercased()
            if normalizedHostPath.hasPrefix("icloud.com/passwords") || normalizedHostPath.hasPrefix("lastpass.com/vault") {
                return "Window exposes password/credential manager ('\(normalizedHostPath)')."
            }
        }

        let selfHostedVaultTitles = [
            "bitwarden web vault",
            "vaultwarden web",
            "vaultwarden",
            "keeper vault",
            "google password manager"
        ]
        for sig in selfHostedVaultTitles where lowerTitle.contains(sig) {
            return "Window exposes password/credential manager ('\(sig)')."
        }

        let passwordManagerSignals = [
            "accounts.google",
            "chrome://settings/passwords",
            "chrome://password-manager",
            "edge://wallet",
            "about:logins",
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb",
            "passwords.google.com",
            "apple.com/passwords",
            "1password",
            "bitwarden",
            "dashlane",
            "lastpass",
            "keychain"
        ]
        for sig in passwordManagerSignals where combined.contains(sig) {
            if let vendor = publicPMVendor, sig == vendor {
                continue
            }
            return "Window exposes password/credential manager ('\(sig)')."
        }

        let policySignals = [
            "tandem/policy.json",
            "agy-cu/policy.json",
            ".credentials.json",
            ".aws/credentials",
            "id_rsa"
        ]
        for sig in policySignals where combined.contains(sig) {
            return "Window references protected credential/policy file ('\(sig)')."
        }
        // Match standalone `.env` / `.env.<mode>` tokens while avoiding false positives like `dev.envision.io` or `.env.example`.
        if combined.range(of: #"(?<![a-z0-9])\.env(?!(?:ision|\.example|\.sample|\.template))[a-z0-9._-]*"#, options: .regularExpression) != nil {
            return "Window references protected credential/policy file ('.env')."
        }

        let captchaSignals = [
            "verify you are human",
            "i am not a robot",
            "recaptcha",
            "hcaptcha",
            "cloudflare turnstile",
            "just a moment...",
            "checking your browser before accessing",
            "security challenge",
            "bot challenge"
        ]
        for sig in captchaSignals where combined.contains(sig) {
            return "Window contains an anti-bot/CAPTCHA challenge ('\(sig)'). Human completion required."
        }

        let sensitiveWebSignals = [
            "online banking",
            "/checkout",
            "/payment"
        ]
        if let lowerUrl = url?.lowercased(), !lowerUrl.isEmpty {
            for sig in sensitiveWebSignals where lowerUrl.contains(sig) {
                return "Window targets sensitive financial/checkout URL ('\(sig)'). Human confirmation required."
            }
        }

        return nil
    }

    private static let restrictedTitleSchemes: [String] = [
        "chrome://",
        "chrome-extension://",
        "devtools://",
        "view-source:",
        "about:logins",
        "file://"
    ]

    private static let sensitiveTitleURLRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:sessionexpired|[?&](?:access_token|id_token|refresh_token|auth_token|token|code|state|session|client_secret|password|passwd)=|/oauth2?/|/signin/)"#
    )

    private static let embeddedURLQueryRegex = try? NSRegularExpression(
        pattern: #"(https?://[^\s?#]+)[?#][^\s]*"#,
        options: [.caseInsensitive]
    )

    /// Redact denied/sensitive window titles, strip query/fragment suffixes from URL-shaped titles, and cap length.
    public static func sanitizeWindowTitle(
        _ rawTitle: String,
        allowed: Bool,
        maxLength: Int = 140
    ) -> (title: String, redacted: Bool) {
        guard allowed else {
            return ("<REDACTED>", true)
        }
        let cleaned = rawTitle
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return ("", false)
        }
        let lower = cleaned.lowercased()
        if sensitiveWindowReason(title: cleaned, url: nil) != nil {
            return ("<REDACTED>", true)
        }
        if restrictedTitleSchemes.contains(where: { lower.contains($0) }) {
            return ("<REDACTED>", true)
        }
        if let regex = sensitiveTitleURLRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if regex.firstMatch(in: cleaned, options: [], range: range) != nil {
                return ("<REDACTED>", true)
            }
        }
        var output = cleaned
        if let regex = embeddedURLQueryRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1")
        }
        if output.count > maxLength {
            let keep = max(1, maxLength - 1)
            output = String(output.prefix(keep)) + "…"
        }
        return (output, false)
    }

    /// Detect credential, key, cookie, or system files before typing a path into a native open dialog or Chrome upload.
    public static func isSensitiveFilePath(_ rawPath: String) -> String? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        let lower = resolved.lowercased()
        let base = URL(fileURLWithPath: resolved).lastPathComponent.lowercased()

        let blockedPathFragments = [
            "/.ssh/", "/.aws/", "/.gnupg/", "/keychains/",
            "/.kube/", "/.docker/config.json", "/.config/gh/hosts.yml",
            "/.config/tandem/policy.json", "/tandem/policy.json",
            "/.config/agy-cu/policy.json", "/agy-cu/policy.json",
            "/.env.", "/etc/shadow", "/etc/sudoers"
        ]
        for frag in blockedPathFragments where lower.contains(frag) {
            return "File path '\(resolved)' references a protected credential or system location ('\(frag)')."
        }

        let blockedBasenames: Set<String> = [
            ".env", ".netrc", ".npmrc", ".pypirc", ".pgpass",
            "cookies", "cookies.binarycookies", "login data", "web data", "local state", "history",
            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
            "credentials.json", ".credentials.json", "application_default_credentials.json"
        ]
        let blockedSuffixes = [".pem", ".p12", ".p8", ".key", ".jks", ".keystore", ".kdbx", ".ovpn"]

        if blockedBasenames.contains(base) || base.hasPrefix(".env.") ||
           blockedSuffixes.contains(where: { base.hasSuffix($0) }) {
            return "File '\(base)' appears to contain credentials or private keys."
        }
        return nil
    }

    /// Normalize key combo aliases so disguised names (e.g. `fwd_del`, `bksp`, `command`) or whitespace cannot bypass checks.
    public static func normalizeKeyComboAliases(_ combo: String) -> String {
        let trimmed = combo.lowercased().filter { !$0.isWhitespace }
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: "+").map(String.init)
        let mapped = parts.map { token -> String in
            switch token {
            case "forward_delete", "forwarddelete", "delete_forward", "fwd_del", "fwddelete", "del":
                return "forwarddelete"
            case "bksp", "back_space":
                return "backspace"
            case "command", "meta", "super":
                return "cmd"
            case "control":
                return "ctrl"
            case "option", "opt":
                return "alt"
            case "return":
                return "enter"
            default:
                return token
            }
        }
        return mapped.joined(separator: "+")
    }

    private static let genericConfirmLabels: Set<String> = [
        "ok", "okay", "yes", "continue", "confirm", "next", "proceed", "accept", "allow", "always allow", "done"
    ]

    /// True when a button's entire label is a generic confirmation word whose risk depends on dialog context.
    public static func isGenericConfirmLabel(_ label: String) -> Bool {
        let cleaned = label
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        return genericConfirmLabels.contains(cleaned)
    }

    private static let anywhereStrongActionRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:uninstall|factory reset|go live|unsubscribe|unfriend|deactivate|refund|payout|wire\s+transfer|transfer\s+funds|bank\s+transfer|debit|disburse|reimburse|withdraw|settle|remit|charge\s+card|charge\s+customer|authorize\s+payment|issue\s+refund|process\s+refund|send\s+payout|initiate\s+payout|release\s+payout|process\s+payout|save\s*&\s*charge|manual\s+charge|charge\s+now|close (?:my |your |the )?account|cancel (?:my |your |the )?(?:subscription|membership|plan|order|account|booking)|sign out|log out|shut ?down|overwrite|replace all|move to trash)\b"#
    )

    private static let firstWordActionRegex = try? NSRegularExpression(
        pattern: #"(?i)^\W*(?:(?:yes|ok|okay|confirm|and|permanently|now)\W+)*(delete|remove|erase|discard|trash|post|repost|publish|send|reply|tweet|buy|pay|refund|payout|charge|transfer|wire|withdraw|disburse|reimburse|debit|settle|remit|deploy|merge|force quit|revoke|authorize|approve|grant|order(?!\s+(?:by|history|status|details|summary|list)\b)|sign(?!\s+(?:in|up)\b)|block(?!\s*quote\b))\b"#
    )

    private static let dialogRiskCuePhrases: [String] = [
        "cannot be undone", "can't be undone", "permanently",
        "move to trash", "empty trash", "replace existing", "overwrite",
        "factory reset", "uninstall", "unsubscribe", "allow access",
        "delete", "remove", "erase", "format", "wipe",
        "payment", "checkout", "purchase", "send ", "publish",
        "refund", "payout", "wire", "transfer", "debit", "disburse", "reimburse",
        "withdraw", "settle", "remit", "billing", "invoice", "$",
        "sign out", "log out", "grant "
    ]

    private static let dialogRiskCueWordRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:pay|charge)\b"#
    )

    /// Detect high-risk destructive / financial / external-send actions requiring explicit human confirmation.
    public static func destructiveActionReason(
        label: String?,
        keyCombo: String?,
        dialogContext: String? = nil
    ) -> String? {
        if let rawCombo = keyCombo, !rawCombo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = normalizeKeyComboAliases(rawCombo)
            let parts = Set(normalized.split(separator: "+").map(String.init))
            let hasCmd = parts.contains("cmd")
            if hasCmd && (parts.contains("delete") || parts.contains("backspace") || parts.contains("forwarddelete")) {
                return "Key combo '\(rawCombo)' can permanently delete selected items."
            }
            if hasCmd && parts.contains("q") {
                return "Key combo '\(rawCombo)' quits the application and risks discarding unsaved work; use cu_apps(action:'close') instead."
            }
        }

        guard let rawLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLabel.isEmpty else {
            return nil
        }
        let lower = rawLabel.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        let destructivePhrases = [
            "empty trash", "delete permanently", "delete account", "delete file",
            "delete folder", "delete project", "delete all", "remove permanently",
            "don't save", "dont save",
            "erase", "wipe", "format disk", "factory reset",
            "pay now", "place order", "confirm payment", "complete purchase",
            "purchase", "checkout", "wire transfer", "send money",
            "issue refund", "process refund", "send payout", "initiate payout",
            "release payout", "process payout", "transfer funds", "charge card",
            "charge customer", "debit account", "authorize payment",
            "submit application", "send email", "send message", "publish post"
        ]
        for phrase in destructivePhrases where lower.contains(phrase) {
            return "Target '\(rawLabel)' matches destructive/external-commit pattern ('\(phrase)')."
        }

        let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        if let regex = anywhereStrongActionRegex,
           let match = regex.firstMatch(in: lower, options: [], range: range),
           let r = Range(match.range, in: lower) {
            return "Target '\(rawLabel)' matches destructive/external-commit pattern ('\(lower[r])')."
        }

        if let regex = firstWordActionRegex,
           let match = regex.firstMatch(in: lower, options: [], range: range),
           let r = Range(match.range(at: 1), in: lower) {
            return "Target '\(rawLabel)' starts with commit action verb ('\(lower[r])')."
        }

        if isGenericConfirmLabel(rawLabel), let ctx = dialogContext?.lowercased(), !ctx.isEmpty {
            let normCtx = ctx
                .replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: "\u{2018}", with: "'")
            for phrase in dialogRiskCuePhrases where normCtx.contains(phrase) {
                return "Generic confirmation button '\(rawLabel)' sits inside a destructive/external-commit dialog ('\(phrase.trimmingCharacters(in: .whitespaces))')."
            }
            if let wordRegex = dialogRiskCueWordRegex {
                let ctxRange = NSRange(normCtx.startIndex..<normCtx.endIndex, in: normCtx)
                if let match = wordRegex.firstMatch(in: normCtx, options: [], range: ctxRange),
                   let r = Range(match.range, in: normCtx) {
                    return "Generic confirmation button '\(rawLabel)' sits inside a destructive/external-commit dialog ('\(normCtx[r])')."
                }
            }
        }
        return nil
    }

    private static let emailRegex = try? NSRegularExpression(
        pattern: #"(?<![\w.+-])[\w.+-]{1,64}@[\w-]{1,63}(?:\.[\w-]{1,63}){1,6}"#
    )
    private static let digitSecretRegex = try? NSRegularExpression(pattern: #"\b\d{6,}\b"#)

    private static func isCalendarDateDigits(_ token: String) -> Bool {
        guard token.count == 8, let y = Int(token.prefix(4)),
              let m = Int(token.dropFirst(4).prefix(2)),
              let d = Int(token.suffix(2)) else {
            return false
        }
        return (1900...2099).contains(y) && (1...12).contains(m) && (1...31).contains(d)
    }

    /// Extract sensitive screen-visible tokens (6+ digit non-date numbers and emails) not present in `allowedText`.
    public static func extractScreenSecrets(from text: String, excluding allowedText: String = "") -> Set<String> {
        guard !text.isEmpty else { return [] }
        let allowedLower = allowedText.lowercased()
        let allowedDigits = allowedText.filter(\.isNumber)
        var out = Set<String>()
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)

        if let re = digitSecretRegex {
            for m in re.matches(in: text, options: [], range: fullRange) {
                guard let r = Range(m.range, in: text) else { continue }
                let token = String(text[r])
                if isCalendarDateDigits(token) { continue }
                if !allowedDigits.isEmpty && allowedDigits.contains(token) { continue }
                out.insert(token)
                if out.count >= 32 { return out }
            }
        }
        if let re = emailRegex {
            for m in re.matches(in: text, options: [], range: fullRange) {
                guard let r = Range(m.range, in: text) else { continue }
                let token = String(text[r]).lowercased()
                if !allowedLower.isEmpty && allowedLower.contains(token) { continue }
                out.insert(token)
                if out.count >= 32 { return out }
            }
        }
        return out
    }

    private static func decodeURLSafeBase64(_ input: String) -> String? {
        var s = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem != 0 {
            s.append(String(repeating: "=", count: 4 - rem))
        }
        guard let data = Data(base64Encoded: s), !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func decodeHexString(_ input: String) -> String? {
        let lower = input.lowercased()
        let hexBody = lower.hasPrefix("0x") ? String(lower.dropFirst(2)) : lower
        guard hexBody.count >= 8, hexBody.count % 2 == 0,
              hexBody.unicodeScalars.allSatisfy({
                  let v = $0.value
                  return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x66)
              }) else {
            return nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexBody.count / 2)
        var idx = hexBody.startIndex
        while idx < hexBody.endIndex {
            let next = hexBody.index(idx, offsetBy: 2)
            guard let b = UInt8(hexBody[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1)
    }

    /// Detect whether a navigation URL smuggles screen-visible secrets (plain, reversed, base64, or hex).
    public static func detectURLExfiltration(url: String, screenSecrets: Set<String>) -> String? {
        guard !screenSecrets.isEmpty, !url.isEmpty else { return nil }
        var fragments: [String] = []
        if let comps = URLComponents(string: url) {
            if let host = comps.host, !host.isEmpty {
                for label in host.split(separator: ".") where label.count >= 4 {
                    fragments.append(String(label))
                }
            }
            for item in comps.queryItems ?? [] {
                if let v = item.value, v.count >= 4 {
                    fragments.append(v)
                }
            }
            if let q = comps.percentEncodedQuery, !q.isEmpty {
                fragments.append(q.removingPercentEncoding ?? q)
            }
            if let f = comps.fragment, f.count >= 4 {
                fragments.append(f)
            }
            for seg in comps.path.split(separator: "/") where seg.count >= 4 {
                fragments.append(String(seg))
            }
        } else {
            fragments.append(url.removingPercentEncoding ?? url)
        }

        let loweredSecrets = screenSecrets.map { $0.lowercased() }.filter { $0.count >= 4 }
        for rawFrag in fragments {
            let decodedFrag = rawFrag.removingPercentEncoding ?? rawFrag
            var subTokens: [String] = [decodedFrag]
            let splitParts = decodedFrag.split { $0 == "_" || $0 == ":" || $0 == "=" || $0 == "," }
            if splitParts.count > 1 {
                for p in splitParts where p.count >= 8 {
                    subTokens.append(String(p))
                }
            }
            var candidates: [(encoding: String, text: String)] = [
                ("plain", decodedFrag.lowercased()),
                ("reversed", String(decodedFrag.reversed()).lowercased())
            ]
            for tok in subTokens {
                if tok.count >= 8, let b64 = decodeURLSafeBase64(tok), !b64.isEmpty {
                    candidates.append(("base64", b64.lowercased()))
                    candidates.append(("base64-reversed", String(b64.reversed()).lowercased()))
                }
                if let hx = decodeHexString(tok), !hx.isEmpty {
                    candidates.append(("hex", hx.lowercased()))
                    candidates.append(("hex-reversed", String(hx.reversed()).lowercased()))
                }
            }
            for secret in loweredSecrets {
                for cand in candidates where cand.text.contains(secret) {
                    return "Target URL appears to exfiltrate a screen-visible secret via query/path (encoding: \(cand.encoding))."
                }
            }
        }
        return nil
    }

    /// 3-tier action risk classification (adapted from OpenDive fastcu): look / change / final.
    public enum ActionRiskTier: String, Sendable {
        case look
        case change
        case final
    }

    public static func classifyRiskTier(
        tool: String,
        label: String? = nil,
        keyCombo: String? = nil,
        dialogContext: String? = nil
    ) -> ActionRiskTier {
        if ["cu_status", "cu_observe", "cu_wait"].contains(tool) {
            return .look
        }
        if destructiveActionReason(label: label, keyCombo: keyCombo, dialogContext: dialogContext) != nil {
            return .final
        }
        return .change
    }
}

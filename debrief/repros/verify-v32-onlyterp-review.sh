#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="${1:?usage: verify_findings.sh <repo-root>}"
BUILD_DIR="$REPO_ROOT/.build/release"
SCRATCH_BIN="$REPO_ROOT/repros/probe_bin"

cat > "$REPO_ROOT/repros/probe.swift" <<'EOF'
import AgyCUCore
import CoreGraphics
import Darwin
import Foundation

// 1. dialogContextText: real dot-separated pathTags & window-wide fallback
do {
    let winFrame = CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600)
    var nodes: [AXNodeInfo] = []
    // 500+ chars of benign window text BEFORE the sheet
    for i in 0..<6 {
        let filler = String(repeating: "Document paragraph \(i) normal workspace content. ", count: 2)
        nodes.append(AXNodeInfo(
            ref: "e\(i+1)", fingerprint: "f\(i)", pathTag: "0.1.\(i)",
            role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
            valueText: filler, enabled: true, focused: false, isSecret: false,
            frame: CoordinateSpace.globalRect(x: 10, y: Double(10 + i * 20), width: 400, height: 18),
            actions: []
        ))
    }
    let sheetNode = AXNodeInfo(
        ref: "e10", fingerprint: "fs", pathTag: "0.9",
        role: "AXSheet", subrole: nil, title: "Confirm", descriptionText: "",
        valueText: "", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 200, y: 200, width: 400, height: 180),
        actions: []
    )
    let sheetMsg = AXNodeInfo(
        ref: "e11", fingerprint: "fm", pathTag: "0.9.0",
        role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
        valueText: "Permanently delete 5 files? This cannot be undone.", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 220, y: 220, width: 320, height: 24),
        actions: []
    )
    let sheetOK = AXNodeInfo(
        ref: "e12", fingerprint: "fo", pathTag: "0.9.1",
        role: "AXButton", subrole: nil, title: "OK", descriptionText: "",
        valueText: "", enabled: true, focused: true, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 500, y: 340, width: 80, height: 28),
        actions: ["AXPress"]
    )
    nodes.append(contentsOf: [sheetNode, sheetMsg, sheetOK])
    let snap = AXSnapshot(
        epoch: 1, windowId: 1, pid: 100, windowFrame: winFrame,
        windowTitle: "Editor", urlHint: nil, nodes: nodes,
        elementsByRef: [:], focusRef: "e12", secretRects: [], secretCount: 0,
        truncated: false, visitedCount: nodes.count
    )
    let ctx = AXEngine.dialogContextText(for: sheetOK, in: snap)
    let reason = SecurityPolicy.destructiveActionReason(label: "OK", keyCombo: nil, dialogContext: ctx)
    print("[F1a_sheet_truncated] contains_delete=\(ctx?.contains("delete") ?? false) ctx_len=\(ctx?.count ?? 0) destructive_reason=\(reason ?? "nil")")

    // F1b: false positive — benign sheet preceded by background window text mentioning "delete"
    let bgWarn = AXNodeInfo(
        ref: "e1", fingerprint: "bg", pathTag: "0.1.0",
        role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
        valueText: "Tip: you can delete old drafts from Settings.", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 300, height: 20),
        actions: []
    )
    let savedMsg = AXNodeInfo(
        ref: "e3", fingerprint: "sm", pathTag: "0.9.0",
        role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
        valueText: "Preferences saved.", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 220, y: 220, width: 200, height: 24),
        actions: []
    )
    let snapFP = AXSnapshot(
        epoch: 1, windowId: 1, pid: 100, windowFrame: winFrame,
        windowTitle: "Editor", urlHint: nil, nodes: [bgWarn, sheetNode, savedMsg, sheetOK],
        elementsByRef: [:], focusRef: "e12", secretRects: [], secretCount: 0,
        truncated: false, visitedCount: 4
    )
    let ctxFP = AXEngine.dialogContextText(for: sheetOK, in: snapFP)
    let reasonFP = SecurityPolicy.destructiveActionReason(label: "OK", keyCombo: nil, dialogContext: ctxFP)
    print("[F1b_benign_sheet_fp] ctx='\(ctxFP ?? "nil")' destructive_reason=\(reasonFP ?? "nil")")

    // F1c: rootElement sheet (pathTag starts with "sheet.0", "sheet.1.0")
    let rootMsg = AXNodeInfo(
        ref: "e1", fingerprint: "rm", pathTag: "sheet.0",
        role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
        valueText: "Save complete.", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 200, height: 20),
        actions: []
    )
    let rootOK = AXNodeInfo(
        ref: "e2", fingerprint: "ro", pathTag: "sheet.1.0",
        role: "AXButton", subrole: nil, title: "OK", descriptionText: "",
        valueText: "", enabled: true, focused: true, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 100, y: 60, width: 80, height: 28),
        actions: ["AXPress"]
    )
    let otherMsg = AXNodeInfo(
        ref: "e3", fingerprint: "om", pathTag: "sheet.2.0",
        role: "AXStaticText", subrole: nil, title: "", descriptionText: "",
        valueText: "Unrelated help: delete cache if slow.", enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 90, width: 250, height: 20),
        actions: []
    )
    let rootSnap = AXSnapshot(
        epoch: 1, windowId: 1, pid: 100, windowFrame: winFrame,
        windowTitle: "Sheet", urlHint: nil, nodes: [rootMsg, rootOK, otherMsg],
        elementsByRef: [:], focusRef: "e2", secretRects: [], secretCount: 0,
        truncated: false, visitedCount: 3
    )
    let ctxRoot = AXEngine.dialogContextText(for: rootOK, in: rootSnap)
    print("[F1c_root_sheet_dot_path] ctx='\(ctxRoot ?? "nil")' (includes unrelated sibling due to '/' split)")
}

// 2. chromeSensitiveSignals vs sensitiveWindowReason split-brain
do {
    let publicURL = "https://www.1password.com/pricing"
    let swiftDecision = SecurityPolicy.sensitiveWindowReason(title: "1Password Pricing", url: publicURL)
    let asList = SecurityPolicy.chromeSensitiveSignals
    let asMatchesPublic = asList.filter { publicURL.lowercased().contains($0) }
    let script = ChromeBridge.atomicJSScript()
    let scriptHas1PW = script.contains("\"1password\"")
    print("[F2a_1pw_marketing_split_brain] swift_reason=\(swiftDecision ?? "nil") as_matches=\(asMatchesPublic) atomicJSScript_has_1password=\(scriptHas1PW)")

    let vaultCases: [(String, String)] = [
        ("Proton Pass", "https://pass.proton.me/"),
        ("NordPass", "https://app.nordpass.com/"),
        ("Dashlane", "https://app.dashlane.com/"),
        ("RoboForm", "https://online.roboform.com/"),
        ("Zoho Vault", "https://vault.zoho.com/"),
        ("Vaultwarden Web", "https://pw.internal.example/"),
        ("Keeper Vault", "https://vault.internal.example/"),
        ("Google Password Manager", "https://example.com/")
    ]
    for (title, url) in vaultCases {
        let sw = SecurityPolicy.sensitiveWindowReason(title: title, url: url) != nil
        let combined = (title + " " + url).lowercased()
        let asHit = asList.filter { combined.contains($0) }
        print("[F2b_vault_as_miss] title='\(title)' url='\(url)' swift_blocks=\(sw) applescript_hits=\(asHit)")
    }

    // Also cross-vendor bypass in isPublicPasswordManagerMarketingURL
    let crossVendor = SecurityPolicy.sensitiveWindowReason(title: "1Password Vault", url: "https://bitwarden.com/pricing")
    print("[F2c_cross_vendor_bypass] title='1Password Vault' url='https://bitwarden.com/pricing' swift_reason=\(crossVendor ?? "nil")")
}

// 3. Key combo alias whitespace bypass (tabs/newlines)
do {
    for combo in ["cmd\t+\tdelete", "cmd\t+\tq", "command\n+\tdel", "meta\t+\tbksp"] {
        let reason = SecurityPolicy.destructiveActionReason(label: nil, keyCombo: combo)
        let parsed: String
        do {
            let stroke = try KeyMap.parseCombo(combo)
            parsed = "PARSED(keyCode=\(stroke.keyCode),flags=\(stroke.flags.rawValue))"
        } catch {
            parsed = "REJECTED"
        }
        print("[F3_key_ws_bypass] combo=\(combo.debugDescription) KeyMap=\(parsed) destructive_reason=\(reason ?? "nil")")
    }
    // Also check unicode/control or prefix edge cases on firstWordActionRegex
    for label in ["Click to Delete", "Go Delete", "Save & Post", "Proceed to Buy"] {
        let reason = SecurityPolicy.destructiveActionReason(label: label, keyCombo: nil)
        print("[F3b_verb_position] label='\(label)' destructive_reason=\(reason ?? "nil")")
    }
}

// 4. GripReaperClient real subprocess: does helper inherit write end of pipe? Does EOF fire when parent closes or dies?
do {
    let marker = CommandLine.arguments[2] + "/grip_marker.txt"
    try? FileManager.default.removeItem(atPath: marker)
    defer { try? FileManager.default.removeItem(atPath: marker) }
    // A tiny helper script that records its open FDs and waits for stdin EOF, writing "EOF" to marker.
    let helperScript = URL(fileURLWithPath: CommandLine.arguments[2] + "/grip_helper.py")
    defer { try? FileManager.default.removeItem(atPath: helperScript.path) }
    let pyCode = """
    import os, sys, time
    fds = sorted(int(x) for x in os.listdir('/dev/fd'))
    data = sys.stdin.buffer.read()
    with open(\(marker.debugDescription), 'w') as f:
        f.write(f"fds={fds} data={data.decode('utf-8', 'replace')!r}\\n")
    """
    try pyCode.write(to: helperScript, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperScript.path)

    let client = GripReaperClient(helper: (URL(fileURLWithPath: "/usr/bin/python3"), [helperScript.path]))
    client.recordKeyDown(55)
    usleep(150_000)
    client.close()
    var got = ""
    for _ in 0..<20 {
        if let s = try? String(contentsOfFile: marker, encoding: .utf8), !s.isEmpty {
            got = s.trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        usleep(50_000)
    }
    print("[F4a_grip_real_subprocess] marker='\(got.isEmpty ? "TIMEOUT_NO_EOF" : got)'")
}

// 4b. Test SIGKILL of a parent process + helper FD inheritance & zombie check
do {
    let scratchDir = CommandLine.arguments[2]
    let marker = scratchDir + "/grip_sigkill_marker.txt"
    let helperPidFile = scratchDir + "/grip_helper.pid"
    let helperScript = URL(fileURLWithPath: scratchDir + "/grip_sigkill_helper.py")
    let pyCode = """
    import os, sys, time
    with open(\(helperPidFile.debugDescription), 'w') as pf:
        pf.write(str(os.getpid()))
    fds = sorted(int(x) for x in os.listdir('/dev/fd'))
    data = sys.stdin.buffer.read()
    with open(\(marker.debugDescription), 'w') as f:
        f.write(f"EOF_RECEIVED fds={fds} data={data.decode('utf-8', 'replace')!r}\\n")
    """
    if CommandLine.arguments.count >= 4 && CommandLine.arguments[3] == "--grip-child-mode" {
        let client = GripReaperClient(helper: (URL(fileURLWithPath: "/usr/bin/python3"), [helperScript.path]))
        client.recordKeyDown(55)
        usleep(500_000)
        sleep(10)
        exit(0)
    }
    try? FileManager.default.removeItem(atPath: marker)
    try? FileManager.default.removeItem(atPath: helperPidFile)
    try pyCode.write(to: helperScript, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperScript.path)

    let parentProc = Process()
    parentProc.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    parentProc.arguments = [CommandLine.arguments[1], scratchDir, "--grip-child-mode"]
    try parentProc.run()
    var helperPid = ""
    for _ in 0..<30 {
        if let s = try? String(contentsOfFile: helperPidFile, encoding: .utf8), !s.isEmpty {
            helperPid = s.trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        usleep(50_000)
    }
    kill(parentProc.processIdentifier, SIGKILL)
    parentProc.waitUntilExit()
    var got = ""
    for _ in 0..<25 {
        if let s = try? String(contentsOfFile: marker, encoding: .utf8), !s.isEmpty {
            got = s.trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        usleep(100_000)
    }
    print("[F4b_grip_sigkill] helper_pid=\(helperPid) marker='\(got.isEmpty ? "TIMEOUT_NO_EOF" : got)'")
    if got.isEmpty, let pidVal = Int32(helperPid) {
        kill(pidVal, SIGKILL)
    }
    try? FileManager.default.removeItem(atPath: marker)
    try? FileManager.default.removeItem(atPath: helperPidFile)
    try? FileManager.default.removeItem(atPath: helperScript.path)
}

// 5. URL secret exfiltration false positives & bypasses
do {
    let pageText = "GitHub issue #123456 posted 20261226 status 1892345678901234567"
    let extracted = SecurityPolicy.extractScreenSecrets(from: pageText)
    for nav in [
        "https://github.com/org/repo/issues/123456",
        "https://x.com/user/status/1892345678901234567",
        "https://example.com/archive/20261226"
    ] {
        let hit = SecurityPolicy.detectURLExfiltration(url: nav, screenSecrets: extracted)
        print("[F5a_url_exfil_fp] nav='\(nav)' hit=\(hit ?? "nil")")
    }
    let secrets: Set<String> = ["849201"]
    for bypass in [
        "https://evil.example/log?h=0x383439323031",
        "https://evil.example/log?x=%2538%2534%2539%2532%2530%2531",
        "https://849201.evil.example/ping",
        "https://evil.example/log?d=prefix_ODQ5MjAx"
    ] {
        let hit = SecurityPolicy.detectURLExfiltration(url: bypass, screenSecrets: secrets)
        print("[F5b_url_exfil_bypass] url='\(bypass)' hit=\(hit ?? "nil")")
    }
}

// 6. analyzeMutationOutcome sensitive redirect false positive on numeric IDs
do {
    let wf = CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600)
    let before = AXSnapshot(epoch: 1, windowId: 1, pid: 10, windowFrame: wf, windowTitle: "Issues", urlHint: "https://github.com/org/repo/issues", nodes: [], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 0)
    let after = AXSnapshot(epoch: 2, windowId: 1, pid: 10, windowFrame: wf, windowTitle: "Issue #404", urlHint: "https://github.com/org/repo/issues/404", nodes: [], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 0)
    let out = AXEngine.analyzeMutationOutcome(tool: "cu_click", targetRef: nil, before: before, after: after)
    print("[F6_redirect_fp] status=\(out.status) url_warning='\(out.urlWarning ?? "nil")'")
}
EOF

swiftc -O \
  -I "$BUILD_DIR" \
  -L "$BUILD_DIR" \
  -lAgyCUCore \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework ScreenCaptureKit \
  -framework Vision \
  -framework JavaScriptCore \
  -framework CoreMedia \
  -framework VideoToolbox \
  -framework OSAKit \
  -framework CryptoKit \
  "$REPO_ROOT/repros/probe.swift" \
  -o "$SCRATCH_BIN"

"$SCRATCH_BIN" "$SCRATCH_BIN" "$REPO_ROOT/repros"

import Foundation
import Darwin
import TandemCore

let args = CommandLine.arguments
let workDir = args.count > 1 ? args[1] : "/tmp/tandem-repro-fallback"
let fm = FileManager.default
try fm.createDirectory(atPath: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

print("=== PROBE 1: reapOrphans live-dir deletion edge cases ===")
do {
    let tmp = "\(workDir)/p1"
    try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    // 1a. processArgs returns nil while chromePid is alive
    let dNil = "\(tmp)/tandem-headless-88881-9223"
    try fm.createDirectory(atPath: dNil, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createSymbolicLink(atPath: "\(dNil)/SingletonLock", withDestinationPath: "Mac.lan-77771")
    var killedNil: [pid_t] = []
    let rNil = ManagedHeadlessChrome.reapOrphans(
        tmpDir: tmp,
        currentPid: getpid(),
        dryRun: false,
        isProcessAlive: { $0 == 77771 },
        processArgs: { _ in nil },
        terminateProcess: { killedNil.append($0); return true }
    )
    print("1a_processArgs_nil: orphans=\(rNil.orphansFound) killed=\(rNil.processesKilled) removed=\(rNil.dirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: dNil)) killedPids=\(killedNil)")

    // 1b. Trailing slash on --user-data-dir=
    let dSlash = "\(tmp)/tandem-headless-88882-9223"
    try fm.createDirectory(atPath: dSlash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createSymbolicLink(atPath: "\(dSlash)/SingletonLock", withDestinationPath: "Mac.lan-77772")
    var killedSlash: [pid_t] = []
    let rSlash = ManagedHeadlessChrome.reapOrphans(
        tmpDir: tmp,
        currentPid: getpid(),
        dryRun: false,
        isProcessAlive: { $0 == 77772 },
        processArgs: { pid in
            if pid == 77772 {
                return ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--headless=new", "--user-data-dir=\(dSlash)/"]
            }
            return nil
        },
        terminateProcess: { killedSlash.append($0); return true }
    )
    print("1b_trailing_slash: orphans=\(rSlash.orphansFound) killed=\(rSlash.processesKilled) removed=\(rSlash.dirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: dSlash)) killedPids=\(killedSlash)")

    // 1c. /var vs /private/var alias
    let varTarget = workDir.hasPrefix("/private/var/") ? workDir : nil
    if let vt = varTarget {
        let alias = "/var/" + vt.dropFirst("/private/var/".count)
        let match = ManagedHeadlessChrome.matchesHeadlessProfileArgs(
            ["chrome", "--headless=new", "--user-data-dir=\(alias)/tandem-headless-123-9223"],
            profileDir: "\(vt)/tandem-headless-123-9223"
        )
        print("1c_private_var_alias: matches=\(match)")
    } else {
        let match = ManagedHeadlessChrome.matchesHeadlessProfileArgs(
            ["chrome", "--headless=new", "--user-data-dir=/var/folders/xx/tandem-headless-123-9223"],
            profileDir: "/private/var/folders/xx/tandem-headless-123-9223"
        )
        print("1c_private_var_alias: matches=\(match)")
    }

    // 1d. terminateProcess returns false -> dir preserved
    let dStub = "\(tmp)/tandem-headless-88883-9223"
    try fm.createDirectory(atPath: dStub, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createSymbolicLink(atPath: "\(dStub)/SingletonLock", withDestinationPath: "Mac.lan-77773")
    let rStub = ManagedHeadlessChrome.reapOrphans(
        tmpDir: tmp,
        currentPid: getpid(),
        dryRun: false,
        isProcessAlive: { $0 == 77773 },
        processArgs: { _ in ["chrome", "--headless=new", "--user-data-dir=\(dStub)"] },
        terminateProcess: { _ in false }
    )
    print("1d_terminate_false: orphans=\(rStub.orphansFound) killed=\(rStub.processesKilled) removed=\(rStub.dirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: dStub))")

    // 1e. SingletonLock is a regular file (not symlink)
    let tmp1e = "\(workDir)/p1e"
    try fm.createDirectory(atPath: tmp1e, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let dReg = "\(tmp1e)/tandem-headless-88884-9223"
    try fm.createDirectory(atPath: dReg, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try "Mac.lan-77774".write(toFile: "\(dReg)/SingletonLock", atomically: true, encoding: .utf8)
    let rReg = ManagedHeadlessChrome.reapOrphans(
        tmpDir: tmp1e,
        currentPid: getpid(),
        dryRun: false,
        isProcessAlive: { $0 == 77774 },
        processArgs: { _ in ["chrome", "--headless=new", "--user-data-dir=\(dReg)"] },
        terminateProcess: { _ in true }
    )
    print("1e_regular_lock_file: orphans=\(rReg.orphansFound) killed=\(rReg.processesKilled) removed=\(rReg.dirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: dReg))")

    // 1f. Symlink entry itself preserved after dryRun=false
    let extTarget = "\(workDir)/p1-ext-target"
    try fm.createDirectory(atPath: extTarget, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let dSym = "\(tmp)/tandem-headless-88885-9223"
    try fm.createSymbolicLink(atPath: dSym, withDestinationPath: extTarget)
    _ = ManagedHeadlessChrome.reapOrphans(tmpDir: tmp, currentPid: getpid(), dryRun: false, isProcessAlive: { _ in false })
    var st = stat()
    let symStillExists = (lstat(dSym, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFLNK)
    print("1f_symlink_preserved: symlinkExists=\(symStillExists) targetExists=\(fm.fileExists(atPath: extTarget))")
}

print("\n=== PROBE 2: Daemon-mode same-PID profileDir collision ===")
do {
    let wA = ManagedHeadlessChrome(port: 9223)
    let wB = ManagedHeadlessChrome(port: 9223)
    print("2a_same_pid_profile_collision: samePath=\(wA.profileDir == wB.profileDir) path=\(wA.profileDir)")

    // Prove stop() on worker B deletes the shared profileDir created for worker A (using scratch dir)
    let sharedDir = "\(workDir)/p2-shared-profile"
    try fm.createDirectory(atPath: sharedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try "active-session-a".write(toFile: "\(sharedDir)/marker.txt", atomically: true, encoding: .utf8)
    let sA = ManagedHeadlessChrome(port: 19223, profileDir: sharedDir)
    let sB = ManagedHeadlessChrome(port: 19223, profileDir: sharedDir)
    let existedBefore = fm.fileExists(atPath: sA.profileDir)
    sB.stop()
    let existsAfterBStop = fm.fileExists(atPath: sA.profileDir)
    print("2b_workerB_stop_wipes_workerA_dir: existedBefore=\(existedBefore) existsAfterBStop=\(existsAfterBStop)")
    _ = sA
}

print("\n=== PROBE 3: ensureHeadlessChrome overwrites worker and triggers deinit.stop under lock ===")
do {
    let bridge = ChromeBridge()
    let pA = "\(workDir)/p3-worker-a"
    try fm.createDirectory(atPath: pA, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let wA = ManagedHeadlessChrome(port: 19291, profileDir: pA)
    bridge.attachHeadlessChromeForTesting(wA)
    // Calling ensureHeadlessChrome on a DIFFERENT port (with invalid Chrome binary? No, don't spawn Chrome!
    // Use an unreachable port and verify deinit behavior: start() actually runs Chrome if present, so DO NOT call ensureHeadlessChrome with a valid port!)
    // Instead test deinit-stop when detached by releasing last ref, and note code-path for ensureHeadlessChrome port swap!
    // Wait: we can also test invalid port returns nil cleanly:
    let bad = bridge.ensureHeadlessChrome(port: 0)
    print("3a_ensureHeadlessChrome_port0: returned=\(String(describing: bad)) existingStillAlive=\(fm.fileExists(atPath: pA))")
    // Now test cu_release(close_chrome: false) stops attached headless Chrome!
    let sess = CUSession(chromeBridge: bridge, startEventTap: false)
    let taskSem = DispatchSemaphore(value: 0)
    var relOk = false
    Task {
        let resp = await sess.callTool(name: "cu_release", args: ["close_chrome": false, "close_apps": false])
        relOk = !resp.isError
        taskSem.signal()
    }
    taskSem.wait()
    print("3b_cu_release_close_chrome_false: ok=\(relOk) dirExistsAfter=\(fm.fileExists(atPath: pA))")
}

print("\n=== PROBE 4: ProcessAttribution.processArguments edge cases ===")
do {
    print("4a_pid0: \(String(describing: ProcessAttribution.processArguments(of: 0)))")
    print("4b_pid_neg1: \(String(describing: ProcessAttribution.processArguments(of: -1)))")
    print("4c_pid_dead: \(String(describing: ProcessAttribution.processArguments(of: 999999)))")

    func spawnAndRead(helper: String, execArgs: [String], label: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helper)
        p.arguments = execArgs
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try! p.run()
        // Wait for READY:<pid>\n
        let data = out.fileHandleForReading.availableData
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let got = ProcessAttribution.processArguments(of: p.processIdentifier)
        print("\(label): ready='\(text)' pid=\(p.processIdentifier) args=\(String(describing: got)) count=\(got?.count ?? -1)")
        p.terminate()
        p.waitUntilExit()
    }

    let helper = "\(workDir)/argv_helper"
    if fm.isExecutableFile(atPath: helper) {
        spawnAndRead(helper: helper, execArgs: ["arg with spaces", "", "café", "--headless=new"], label: "4d_spaces_empty_utf8")
        spawnAndRead(helper: helper, execArgs: ["--exec-empty-argv0"], label: "4e_empty_argv0")
        spawnAndRead(helper: helper, execArgs: ["--exec-many-args"], label: "4f_many_args_4100")
    } else {
        print("4d_skipped: argv_helper missing at \(helper)")
    }
}

print("\n=== PROBE 5: Parser edge cases ===")
do {
    let dirCases = [
        "tandem-headless-1-1",
        "tandem-headless-2147483647-65535",
        "tandem-headless-2147483648-9223",
        "tandem-headless--5-9223",
        "tandem-headless-123-65536",
        "tandem-headless-١٢-9223",
        "tandem-headless-123-9223/"
    ]
    for c in dirCases {
        print("5a_dir('\(c)'): \(String(describing: ManagedHeadlessChrome.parseProfileDirName(c)))")
    }

    let lockCases = [
        "-42",
        "host--42",
        "Jöhn-Mac-42",
        "Mac.lan-2",
        "Mac.lan-0",
        "Mac.lan-999999999999",
        "Mac.lan-42 "
    ]
    for c in lockCases {
        print("5b_lock('\(c)'): \(String(describing: ManagedHeadlessChrome.parseSingletonLockTarget(c)))")
    }

    let argCases: [(String, [String])] = [
        ("headless_false", ["chrome", "--headless=false"]),
        ("headless_0", ["chrome", "--headless=0"]),
        ("headless_after_dashdash", ["chrome", "--", "--headless"]),
        ("headless_upper", ["chrome", "--HEADLESS=NEW"]),
        ("gui_with_tandem_dir", ["chrome", "--user-data-dir=/tmp/tandem-headless-custom"]),
        ("gui_normal", ["chrome", "--user-data-dir=/Users/test/Library/Application Support/Google/Chrome"])
    ]
    for (name, a) in argCases {
        print("5c_isHeadless(\(name)): \(ManagedHeadlessChrome.isHeadlessChromeArgs(a))")
    }

    let matchCases: [(String, [String], String)] = [
        ("trailing_slash_in_arg", ["chrome", "--headless=new", "--user-data-dir=/private/tmp/tandem-headless-1-9223/"], "/private/tmp/tandem-headless-1-9223"),
        ("trailing_slash_in_dir", ["chrome", "--headless=new", "--user-data-dir=/private/tmp/tandem-headless-1-9223"], "/private/tmp/tandem-headless-1-9223/"),
        ("double_slash_in_arg", ["chrome", "--headless=new", "--user-data-dir=/private/tmp//tandem-headless-1-9223"], "/private/tmp/tandem-headless-1-9223"),
        ("var_alias", ["chrome", "--headless=new", "--user-data-dir=/var/folders/a/tandem-headless-1-9223"], "/private/var/folders/a/tandem-headless-1-9223"),
        ("upper_headless", ["chrome", "--HEADLESS=NEW", "--user-data-dir=/private/tmp/tandem-headless-1-9223"], "/private/tmp/tandem-headless-1-9223"),
        ("space_in_path", ["chrome", "--headless=new", "--user-data-dir=/private/tmp/my dir/tandem-headless-1-9223"], "/private/tmp/my dir/tandem-headless-1-9223"),
        ("user_data_dir_only_no_headless", ["chrome", "--user-data-dir=/private/tmp/tandem-headless-1-9223"], "/private/tmp/tandem-headless-1-9223")
    ]
    for (name, a, p) in matchCases {
        print("5d_matches(\(name)): \(ManagedHeadlessChrome.matchesHeadlessProfileArgs(a, profileDir: p))")
    }
}

print("\n=== PROBE 6: SessionJournal.reapOrphanedSessions isolation & dryRun ===")
do {
    let jDir = "\(workDir)/p6-journals"
    let hDir = "\(workDir)/p6-headless"
    try fm.createDirectory(atPath: jDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(atPath: hDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let hOrphan = "\(hDir)/tandem-headless-999992-9223"
    try fm.createDirectory(atPath: hOrphan, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    // Custom journalDir without headlessTmpDir should report 0 headless orphans
    let rIso = SessionJournal.reapOrphanedSessions(journalDir: jDir, chromeBridge: nil, dryRun: false)
    print("6a_custom_journalDir_nil_headlessTmp: headlessFound=\(rIso.headlessOrphansFound) headlessRemoved=\(rIso.headlessDirsRemoved)")

    // Missing journalDir WITH headlessTmpDir should reap headless orphan
    let rMiss = SessionJournal.reapOrphanedSessions(journalDir: "\(workDir)/p6-does-not-exist", chromeBridge: nil, dryRun: false, headlessTmpDir: hDir)
    print("6b_missing_journalDir_with_headlessTmp: headlessFound=\(rMiss.headlessOrphansFound) headlessRemoved=\(rMiss.headlessDirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: hOrphan))")
}

print("\n=== PROBE 7: reapOrphans when /private/tmp/tandem-headless dir is replaced by regular file or wrong prefix ===")
do {
    let tmp = "\(workDir)/p7"
    try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // Case: parentPid is dead (999993) and dir is actually a regular file
    let regPath = "\(tmp)/tandem-headless-999993-9223"
    try "not-a-dir".write(toFile: regPath, atomically: true, encoding: .utf8)
    let rFile = ManagedHeadlessChrome.reapOrphans(tmpDir: tmp, currentPid: getpid(), dryRun: false, isProcessAlive: { _ in false })
    print("7a_entry_is_regular_file: scanned=\(rFile.scannedDirs) orphans=\(rFile.orphansFound) removed=\(rFile.dirsRemoved) existsAfter=\(fm.fileExists(atPath: regPath))")

    // Case: tmpDir passed with trailing slash
    let dTrailing = "\(tmp)/tandem-headless-999994-9223"
    try fm.createDirectory(atPath: dTrailing, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createSymbolicLink(atPath: "\(dTrailing)/SingletonLock", withDestinationPath: "Mac.lan-77779")
    var killedTrail: [pid_t] = []
    let rTrail = ManagedHeadlessChrome.reapOrphans(
        tmpDir: tmp + "/",
        currentPid: getpid(),
        dryRun: false,
        isProcessAlive: { $0 == 77779 },
        processArgs: { _ in ["chrome", "--headless=new", "--user-data-dir=\(dTrailing)"] },
        terminateProcess: { killedTrail.append($0); return true }
    )
    print("7b_tmpDir_trailing_slash: orphans=\(rTrail.orphansFound) killed=\(rTrail.processesKilled) removed=\(rTrail.dirsRemoved) killedPids=\(killedTrail)")

    // Case: tmpDir passed as /var/... instead of /private/var/... (if workDir is under /private/var)
    if workDir.hasPrefix("/private/var/") {
        let aliasTmp = "/var/" + tmp.dropFirst("/private/var/".count)
        let dVar = "\(tmp)/tandem-headless-999995-9223"
        try fm.createDirectory(atPath: dVar, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(atPath: "\(dVar)/SingletonLock", withDestinationPath: "Mac.lan-77780")
        var killedVar: [pid_t] = []
        let rVar = ManagedHeadlessChrome.reapOrphans(
            tmpDir: aliasTmp,
            currentPid: getpid(),
            dryRun: false,
            isProcessAlive: { $0 == 77780 },
            processArgs: { _ in ["chrome", "--headless=new", "--user-data-dir=\(dVar)"] },
            terminateProcess: { killedVar.append($0); return true }
        )
        print("7c_tmpDir_var_alias: orphans=\(rVar.orphansFound) killed=\(rVar.processesKilled) removed=\(rVar.dirsRemoved) dirExistsAfter=\(fm.fileExists(atPath: dVar)) killedPids=\(killedVar)")
    }
}

import CoreGraphics
import Darwin
import Foundation

/// Tracks currently held synthetic keys and mouse buttons for out-of-process crash recovery.
public struct GripHeldState: Equatable, Sendable {
    public private(set) var items: [String] = []

    public init() {}

    /// Apply a `+k<code>`, `-k<code>`, `+b<button>`, or `-b<button>` protocol line.
    public mutating func apply(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1, let op = trimmed.first else { return }
        let token = String(trimmed.dropFirst())
        guard token.hasPrefix("k") || token.hasPrefix("b"), Int(token.dropFirst()) != nil else { return }
        items.removeAll { $0 == token }
        if op == "+" {
            items.append(token)
        }
    }

    /// Return held inputs in LIFO order (last pressed comes up first).
    public func releaseDescriptors() -> [(isMouse: Bool, code: Int)] {
        items.reversed().compactMap { token in
            guard token.count > 1, let code = Int(token.dropFirst()) else { return nil }
            if token.hasPrefix("b") {
                return (isMouse: true, code: code)
            }
            if token.hasPrefix("k") {
                return (isMouse: false, code: code)
            }
            return nil
        }
    }

    /// Post synthetic release events for all remaining held inputs to the HID event tap.
    public func postReleaseEvents(syntheticTag: Int64) {
        let cursor = CGEvent(source: nil)?.location ?? .zero
        for desc in releaseDescriptors() {
            let ev: CGEvent?
            if desc.isMouse {
                let (mouseType, button): (CGEventType, CGMouseButton) = {
                    switch desc.code {
                    case 1: return (.rightMouseUp, .right)
                    case 2: return (.otherMouseUp, .center)
                    default: return (.leftMouseUp, .left)
                    }
                }()
                ev = CGEvent(mouseEventSource: nil, mouseType: mouseType, mouseCursorPosition: cursor, mouseButton: button)
            } else {
                ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(desc.code), keyDown: false)
                ev?.flags = []
            }
            if let ev {
                ev.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
                ev.post(tap: .cghidEventTap)
            }
        }
    }
}

/// Out-of-process stuck-key/button crash reaper inspired by TerpPilot's `Grip.swift`.
/// The parent sends `+k`/`+b` before posting synthetic down events and `-k`/`-b` after release.
/// If the parent crashes or is SIGKILL'd, pipe EOF triggers immediate LIFO release by the helper.
public final class GripReaperClient: @unchecked Sendable {
    private let lock = NSLock()
    private var writeFd: Int32 = -1
    private let helperSpec: (program: URL, arguments: [String])?
    private var closed = false

    public init(helper: (program: URL, arguments: [String])? = nil) {
        self.helperSpec = helper
    }

    public static func defaultHelperSpec(syntheticTag: Int64) -> (program: URL, arguments: [String])? {
        if TandemEnv.get("TANDEM_GRIP_HELPER", legacy: "AGY_CU_GRIP_HELPER") == "0" {
            return nil
        }
        let exePath = CommandLine.arguments.first.flatMap { arg -> String? in
            if arg.hasPrefix("/") { return arg }
            return Bundle.main.executablePath
        } ?? Bundle.main.executablePath
        guard let path = exePath, !path.isEmpty else { return nil }
        let base = URL(fileURLWithPath: path).lastPathComponent
        if base == "tandem-tests" || base == "agy-cu-tests" || base.contains("xctest") {
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return (URL(fileURLWithPath: path), ["--grip-helper", "--tag", "\(syntheticTag)"])
    }

    private static func mouseButtonCode(_ button: MouseButtonType) -> Int {
        switch button {
        case .left: return 0
        case .right: return 1
        case .middle: return 2
        }
    }

    private func startLocked() -> Int32 {
        guard let spec = helperSpec else { return -1 }
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = spec.program
        proc.arguments = spec.arguments
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return -1
        }
        // Close the read end in the parent; duplicate the write end with O_CLOEXEC so
        // child processes (e.g. --osa-worker, launched apps) never inherit it and delay EOF.
        try? pipe.fileHandleForReading.close()
        let rawWrite = pipe.fileHandleForWriting.fileDescriptor
        let dupFd = fcntl(rawWrite, F_DUPFD_CLOEXEC, 3)
        try? pipe.fileHandleForWriting.close()
        if dupFd >= 0 {
            _ = fcntl(dupFd, F_SETNOSIGPIPE, 1)
        }
        return dupFd
    }

    public func send(_ line: String) {
        guard helperSpec != nil else { return }
        let bytes = Array((line + "\n").utf8)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        for _ in 0..<2 {
            if writeFd < 0 {
                writeFd = startLocked()
            }
            guard writeFd >= 0 else { return }
            let written = bytes.withUnsafeBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return Darwin.write(writeFd, base, buf.count)
            }
            if written == bytes.count {
                return
            }
            Darwin.close(writeFd)
            writeFd = -1
        }
    }

    public func recordMouseDown(_ button: MouseButtonType) {
        send("+b\(Self.mouseButtonCode(button))")
    }

    public func recordMouseUp(_ button: MouseButtonType) {
        send("-b\(Self.mouseButtonCode(button))")
    }

    public func recordKeyDown(_ code: CGKeyCode) {
        send("+k\(code)")
    }

    public func recordKeyUp(_ code: CGKeyCode) {
        send("-k\(code)")
    }

    public func close() {
        lock.lock()
        closed = true
        if writeFd >= 0 {
            Darwin.close(writeFd)
            writeFd = -1
        }
        lock.unlock()
    }

    deinit {
        close()
    }

    /// Helper loop executed by `tandem --grip-helper --tag <int64>`.
    /// Reads protocol lines until pipe EOF; if anything remains held, posts LIFO release events.
    public static func runHelperLoop(
        syntheticTag: Int64,
        inputFd: Int32 = STDIN_FILENO,
        ignoreSignals: Bool = true,
        onRelease: ((GripHeldState) -> Void)? = nil
    ) {
        if ignoreSignals {
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
        }
        var held = GripHeldState()
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(inputFd, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                break
            }
            pending.append(contentsOf: buf[0..<n])
            while let nlIdx = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex..<nlIdx]
                if let line = String(data: lineData, encoding: .utf8) {
                    held.apply(line)
                }
                pending.removeSubrange(pending.startIndex...nlIdx)
            }
            if pending.count > 4096 {
                pending.removeAll(keepingCapacity: false)
            }
        }
        if !pending.isEmpty, let tail = String(data: pending, encoding: .utf8) {
            held.apply(tail)
        }
        if !held.items.isEmpty {
            if let onRelease {
                onRelease(held)
            } else {
                held.postReleaseEvents(syntheticTag: syntheticTag)
            }
        }
    }
}

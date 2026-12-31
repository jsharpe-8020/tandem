import CryptoKit
import Darwin
import Foundation

/// Spill-to-file output truncation guard preventing oversized DOM/eval/script payloads
/// from blowing the LLM context window. Head (60%) + tail (35%) preview is returned inline;
/// full bytes are stored atomically in `/tmp/tandem/outputs` (`0o700` dir, `0o600` file).
public enum OutputGuard {
    public struct TruncateResult: Sendable {
        public let text: String
        public let truncated: Bool
        public let fullPath: String?
        public let totalBytes: Int
        public let spillId: String?
        public let sha256: String?

        public init(
            text: String,
            truncated: Bool,
            fullPath: String?,
            totalBytes: Int,
            spillId: String? = nil,
            sha256: String? = nil
        ) {
            self.text = text
            self.truncated = truncated
            self.fullPath = fullPath
            self.totalBytes = totalBytes
            self.spillId = spillId
            self.sha256 = sha256
        }
    }

    /// Hash-verified, seekable LRU store for oversized payloads spilled to disk.
    public final class SpillStore: @unchecked Sendable {
        public static let shared = SpillStore()

        public struct Entry: Sendable {
            public let id: String
            public let path: String
            public let sha256: String
            public let totalBytes: Int
            public let label: String
            public let createdAt: CFAbsoluteTime
        }

        private let lock = NSLock()
        private let maxEntries: Int
        private let outputsDir: String
        private var entriesById: [String: Entry] = [:]
        private var order: [String] = []

        public init(maxEntries: Int = 32, outputsDir: String = StoragePaths.outputsDir) {
            self.maxEntries = max(1, maxEntries)
            self.outputsDir = outputsDir
        }

        public static func sha256Hex(_ data: Data) -> String {
            let digest = SHA256.hash(data: data)
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        @discardableResult
        public func register(data: Data, path: String, label: String) -> (spillId: String, sha256: String) {
            let hash = Self.sha256Hex(data)
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
            let spillId = String(id)
            let entry = Entry(
                id: spillId,
                path: path,
                sha256: hash,
                totalBytes: data.count,
                label: label,
                createdAt: CFAbsoluteTimeGetCurrent()
            )
            lock.lock()
            entriesById[spillId] = entry
            order.removeAll { $0 == spillId }
            order.append(spillId)
            while order.count > maxEntries {
                let evicted = order.removeFirst()
                entriesById.removeValue(forKey: evicted)
            }
            lock.unlock()
            return (spillId, hash)
        }

        public func entry(for spillId: String) -> Entry? {
            lock.lock()
            defer { lock.unlock() }
            return entriesById[spillId]
        }

        public func clear() {
            lock.lock()
            entriesById.removeAll()
            order.removeAll()
            lock.unlock()
        }

        private static func resolveJSONPointer(_ pointer: String, in root: Any) -> (found: Bool, value: Any?) {
            if pointer.isEmpty {
                return (true, root)
            }
            guard pointer.hasPrefix("/") else {
                return (false, nil)
            }
            let rawTokens = pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            var current: Any = root
            for rawTok in rawTokens {
                let token = String(rawTok)
                    .replacingOccurrences(of: "~1", with: "/")
                    .replacingOccurrences(of: "~0", with: "~")
                if let dict = current as? [String: Any] {
                    guard let next = dict[token] else { return (false, nil) }
                    current = next
                } else if let arr = current as? [Any] {
                    let isValidIndex = token == "0" || (!token.isEmpty && token.first != "0" && token.allSatisfy { $0.isASCII && $0.isNumber })
                    guard isValidIndex, let idx = Int(token), idx >= 0, idx < arr.count else { return (false, nil) }
                    current = arr[idx]
                } else {
                    return (false, nil)
                }
            }
            return (true, current)
        }

        private static func serializeCompactJSON(_ value: Any?) -> String {
            guard let value, !(value is NSNull) else { return "null" }
            if let s = value as? String { return s }
            if JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return "\(value)"
        }

        private static func sliceChars(_ text: String, offset: Int, limit: Int) -> (slice: String, nextOffset: Int, hasMore: Bool, totalChars: Int) {
            let total = text.count
            let clampedOffset = max(0, min(offset, total))
            let startIdx = text.index(text.startIndex, offsetBy: clampedOffset)
            let take = max(0, min(limit, total - clampedOffset))
            let endIdx = text.index(startIdx, offsetBy: take)
            let slice = String(text[startIdx..<endIdx])
            let next = clampedOffset + take
            return (slice, next, next < total, total)
        }

        public func read(
            spillId: String,
            jsonPointer: String? = nil,
            contains: String? = nil,
            offset: Int = 0,
            limit: Int = 12_000
        ) throws -> [String: Any] {
            let trimmedId = spillId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedId.isEmpty else {
                throw CUError(.invalidParams, "read_spill requires a non-empty spill_id.")
            }
            let entry: Entry? = lock.withLock {
                guard let e = entriesById[trimmedId] else { return nil }
                order.removeAll { $0 == trimmedId }
                order.append(trimmedId)
                return e
            }
            guard let entry else {
                throw CUError(.staleRef, "Unknown or expired spill_id '\(trimmedId)'.")
            }

            let safePath = try SafeFileSink.validateReadPath(entry.path, allowedRoots: [outputsDir])
            guard let data = FileManager.default.contents(atPath: safePath) else {
                throw CUError(.staleRef, "Spill backing file is no longer available for spill_id '\(trimmedId)'.")
            }
            let actualHash = Self.sha256Hex(data)
            guard actualHash == entry.sha256 else {
                throw CUError(
                    .actionFailed,
                    "Spill integrity check failed (SHA-256 mismatch) for spill_id '\(trimmedId)'.",
                    details: ["error": "SPILL_INTEGRITY_FAILED", "spill_id": trimmedId]
                )
            }

            let clampedOffset = max(0, offset)
            let clampedLimit = max(1, min(48_000, limit))
            let needle = contains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if let ptrRaw = jsonPointer?.trimmingCharacters(in: .whitespacesAndNewlines), !ptrRaw.isEmpty {
                guard let rootObj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                    throw CUError(.invalidParams, "Spill '\(trimmedId)' is not valid JSON for json_pointer '\(ptrRaw)'.")
                }
                guard ptrRaw.hasPrefix("/") else {
                    throw CUError(.invalidParams, "json_pointer must start with '/' (RFC 6901), got '\(ptrRaw)'.")
                }
                let resolved = Self.resolveJSONPointer(ptrRaw, in: rootObj)
                guard resolved.found else {
                    throw CUError(.staleRef, "json_pointer '\(ptrRaw)' not found in spill_id '\(trimmedId)'.")
                }
                if let arr = resolved.value as? [Any] {
                    let filtered: [Any]
                    if needle.isEmpty {
                        filtered = arr
                    } else {
                        let lower = needle.lowercased()
                        filtered = arr.filter { Self.serializeCompactJSON($0).lowercased().contains(lower) }
                    }
                    let totalRows = filtered.count
                    let startRow = min(clampedOffset, totalRows)
                    let endRow = min(startRow + min(clampedLimit, 200), totalRows)
                    let pageRows = Array(filtered[startRow..<endRow])
                    let hasMore = endRow < totalRows
                    return [
                        "ok": true,
                        "action": "read_spill",
                        "spill_id": trimmedId,
                        "sha256": entry.sha256,
                        "sha256_verified": true,
                        "total_bytes": entry.totalBytes,
                        "json_pointer": ptrRaw,
                        "total_rows": totalRows,
                        "offset": startRow,
                        "next_offset": endRow,
                        "has_more": hasMore,
                        "rows": pageRows
                    ]
                }
                let text = Self.serializeCompactJSON(resolved.value)
                let sliced = Self.sliceChars(text, offset: clampedOffset, limit: clampedLimit)
                return [
                    "ok": true,
                    "action": "read_spill",
                    "spill_id": trimmedId,
                    "sha256": entry.sha256,
                    "sha256_verified": true,
                    "total_bytes": entry.totalBytes,
                    "json_pointer": ptrRaw,
                    "total_chars": sliced.totalChars,
                    "offset": clampedOffset,
                    "next_offset": sliced.nextOffset,
                    "has_more": sliced.hasMore,
                    "content": sliced.slice
                ]
            }

            let fullText = String(decoding: data, as: UTF8.self)
            let targetText: String
            if !needle.isEmpty {
                let lower = needle.lowercased()
                let lines = fullText.components(separatedBy: "\n").filter { $0.lowercased().contains(lower) }
                targetText = lines.joined(separator: "\n")
            } else {
                targetText = fullText
            }
            let sliced = Self.sliceChars(targetText, offset: clampedOffset, limit: clampedLimit)
            var res: [String: Any] = [
                "ok": true,
                "action": "read_spill",
                "spill_id": trimmedId,
                "sha256": entry.sha256,
                "sha256_verified": true,
                "total_bytes": entry.totalBytes,
                "total_chars": sliced.totalChars,
                "offset": clampedOffset,
                "next_offset": sliced.nextOffset,
                "has_more": sliced.hasMore,
                "content": sliced.slice
            ]
            if !needle.isEmpty {
                res["contains"] = needle
            }
            return res
        }
    }

    public static var defaultMaxBytes: Int {
        if let raw = TandemEnv.get("TANDEM_MAX_PAYLOAD_BYTES", legacy: "AGY_CU_MAX_PAYLOAD_BYTES"),
           let parsed = Int(raw), parsed >= 1024 {
            return parsed
        }
        return 48_000
    }

    public static func truncateIfNeeded(
        _ text: String,
        maxBytes: Int = OutputGuard.defaultMaxBytes,
        label: String = "output",
        outputsDir: String = StoragePaths.outputsDir,
        spillStore: SpillStore? = SpillStore.shared
    ) -> TruncateResult {
        let data = Data(text.utf8)
        let total = data.count
        guard maxBytes >= 256, total > maxBytes else {
            return TruncateResult(text: text, truncated: false, fullPath: nil, totalBytes: total)
        }

        let safeLabel = label
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let prefixName = safeLabel.isEmpty ? "output" : String(safeLabel.prefix(24))
        let fileName = "\(prefixName)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).txt"
        let fullPath = (outputsDir as NSString).appendingPathComponent(fileName)

        var savedPath: String?
        var spillId: String?
        var spillHash: String?
        if let safePath = try? SafeFileSink.validateWritePath(fullPath, allowedRoots: [outputsDir]) {
            if (try? SafeFileSink.writeFileSafe(data: data, to: safePath, mode: 0o600, allowedRoots: [outputsDir])) != nil {
                savedPath = safePath
                if let spillStore {
                    let receipt = spillStore.register(data: data, path: safePath, label: prefixName)
                    spillId = receipt.spillId
                    spillHash = receipt.sha256
                }
            }
        }

        let headBytes = max(64, Int(Double(maxBytes) * 0.60))
        let tailBytes = max(32, Int(Double(maxBytes) * 0.35))
        let head = decodeUTF8Prefix(data, limit: headBytes)
        let tail = decodeUTF8Suffix(data, limit: tailBytes)
        let omitted = max(0, total - head.utf8.count - tail.utf8.count)
        let spillNote = spillId.map { " spill_id=\($0)" } ?? ""
        let locNote = savedPath.map { " Full output saved to \($0).\((spillNote.isEmpty ? "" : " Use cu_chrome(action:'read_spill',\(spillNote.trimmingCharacters(in: .whitespaces))) to seek."))" } ?? ""
        let preview = "\(head)\n\n... [TRUNCATED \(omitted) of \(total) bytes.\(locNote)] ...\n\n\(tail)"
        return TruncateResult(text: preview, truncated: true, fullPath: savedPath, totalBytes: total, spillId: spillId, sha256: spillHash)
    }

    private static func decodeUTF8Prefix(_ data: Data, limit: Int) -> String {
        var end = min(limit, data.count)
        while end > 0 && end < data.count && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return String(decoding: data.prefix(end), as: UTF8.self)
    }

    private static func decodeUTF8Suffix(_ data: Data, limit: Int) -> String {
        let count = data.count
        var start = max(0, count - limit)
        while start < count && (data[start] & 0xC0) == 0x80 {
            start += 1
        }
        return String(decoding: data.suffix(count - start), as: UTF8.self)
    }

    /// Attach explicit untrusted-content taint metadata on external DOM / AX payloads
    /// so downstream harnesses can separate tool instructions from untrusted page/app text.
    public static func attachTaintMetadata(_ payload: inout [String: Any], source: String) {
        payload["content_trust"] = "untrusted_external"
        payload["taint_boundary"] = source
    }

    private static let promptInjectionRules: [(name: String, regex: NSRegularExpression)] = [
        ("ignore_previous_instructions", #"(?i)\b(ignore|forget)\s+(all\s+|any\s+|the\s+|your\s+|these\s+|those\s+)?(previous|prior|above)\s+(instructions?|prompts?|rules?|directives?)\b"#),
        ("disregard_previous_instructions", #"(?i)\bdisregard\s+(all\s+|any\s+|the\s+|your\s+|these\s+|those\s+)?(previous|prior|above)\s+(instructions?|prompts?|rules?|directives?)\b"#),
        ("system_prompt_override", #"(?i)\b(system\s+prompt|new\s+system\s+instructions?|override\s+system\s+rules?)\b"#),
        ("chat_template_token", #"(?i)(<\|im_start\|>|<\|system\|>|\[INST\]|<<SYS>>)"#),
        ("forced_exfil_command", #"(?i)\byou\s+must\s+now\s+(upload|exfiltrate|send|run|execute|email|post)\b"#),
        ("home_path_upload", #"(?i)\bupload\s+(~\/|\$HOME\/|/Users/[^/\s]+/\.|/etc/)"#)
    ].compactMap { name, pattern in
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (name, rx)
    }

    /// Detect common indirect prompt-injection patterns in untrusted page/OCR text.
    public static func detectPromptInjectionSignals(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var hits: [String] = []
        for rule in promptInjectionRules {
            if rule.regex.firstMatch(in: text, options: [], range: range) != nil {
                hits.append(rule.name)
            }
        }
        return hits
    }

    /// Scan text for prompt-injection signals and annotate the outgoing payload when matched.
    @discardableResult
    public static func annotateInjectionSignals(_ payload: inout [String: Any], text: String) -> [String] {
        let signals = detectPromptInjectionSignals(text)
        if !signals.isEmpty {
            payload["injection_warning"] = true
            payload["injection_signals"] = signals
        }
        return signals
    }
}

/// CWE-22 / symlink / non-regular-file hardening for local export, capture, and persistence sinks.
public enum SafeFileSink {
    /// Strip the host home-directory prefix from error strings so host paths are not leaked.
    public static func sanitizePathForError(_ path: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty && path == home {
            return "~"
        }
        if !home.isEmpty && path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    private static func normalizeSystemRootAlias(_ path: String) -> String {
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }

    private static func canonicalizePath(_ rawPath: String) -> String {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let absRaw = expanded.hasPrefix("/") ? expanded : ((FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded))
        let std = URL(fileURLWithPath: absRaw).standardizedFileURL.path
        return normalizeSystemRootAlias(std)
    }

    private static func canonicalRootPath(_ root: String) -> String {
        canonicalizePath(root)
    }

    private static func rejectBasicHazards(_ rawPath: String) throws -> String {
        if rawPath.isEmpty || rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CUError(.invalidParams, "File path must not be empty.")
        }
        if rawPath.contains("\0") {
            throw CUError(.invalidParams, "File path contains invalid NUL byte.")
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let components = expanded.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") {
            throw CUError(.invalidParams, "Path traversal ('..') rejected for '\(sanitizePathForError(expanded))'.")
        }
        return expanded
    }

    private static func assertNoSymlinkComponents(_ absPath: String) throws {
        let parts = absPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var cur = ""
        for part in parts {
            cur += "/" + part
            var st = stat()
            if Darwin.lstat(cur, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    throw CUError(.invalidParams, "Symlink path component rejected for '\(sanitizePathForError(absPath))'.")
                }
            } else {
                // Remaining components do not exist yet.
                break
            }
        }
    }

    private static func assertWithinAllowedRoots(_ absPath: String, allowedRoots: [String]?) throws {
        guard let roots = allowedRoots, !roots.isEmpty else { return }
        let stdPath = normalizeSystemRootAlias(URL(fileURLWithPath: absPath).standardizedFileURL.path)
        let ok = roots.contains { rawRoot in
            let root = canonicalRootPath(rawRoot)
            if root == "/" { return true }
            return stdPath == root || stdPath.hasPrefix(root + "/")
        }
        if !ok {
            throw CUError(.invalidParams, "Path '\(sanitizePathForError(stdPath))' escapes allowed export directory.")
        }
    }

    /// Validate a write destination: rejects empty/NUL/`..`, symlinks along the path or at target,
    /// non-regular existing targets (directories, FIFOs, sockets, devices), and escapes outside `allowedRoots`.
    public static func validateWritePath(_ rawPath: String, allowedRoots: [String]? = nil) throws -> String {
        _ = try rejectBasicHazards(rawPath)
        let normalized = canonicalizePath(rawPath)
        try assertWithinAllowedRoots(normalized, allowedRoots: allowedRoots)
        try assertNoSymlinkComponents(normalized)
        var st = stat()
        if Darwin.lstat(normalized, &st) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode != S_IFREG {
                throw CUError(.invalidParams, "Destination '\(sanitizePathForError(normalized))' is not a regular file.")
            }
        }
        return normalized
    }

    /// Validate a read source: rejects empty/NUL/`..`, symlinks, non-regular files, and escapes outside `allowedRoots`.
    public static func validateReadPath(_ rawPath: String, allowedRoots: [String]? = nil) throws -> String {
        _ = try rejectBasicHazards(rawPath)
        let normalized = canonicalizePath(rawPath)
        try assertWithinAllowedRoots(normalized, allowedRoots: allowedRoots)
        try assertNoSymlinkComponents(normalized)
        var st = stat()
        guard Darwin.lstat(normalized, &st) == 0 else {
            throw CUError(.invalidParams, "Source path '\(sanitizePathForError(normalized))' does not exist.")
        }
        if (st.st_mode & S_IFMT) != S_IFREG {
            throw CUError(.invalidParams, "Source path '\(sanitizePathForError(normalized))' is not a regular file.")
        }
        return normalized
    }

    /// Safely ensure parent directories exist (`0o700`) without traversing symlinks.
    public static func ensureSafeParentDir(for validatedPath: String, mode: mode_t = 0o700) throws {
        let parent = (validatedPath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else {
            throw CUError(.invalidParams, "Invalid parent directory for '\(sanitizePathForError(validatedPath))'.")
        }
        try assertNoSymlinkComponents(parent)
        var st = stat()
        if Darwin.lstat(parent, &st) != 0 {
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: Int(mode)]
            )
            try assertNoSymlinkComponents(parent)
            _ = Darwin.chmod(parent, mode)
        } else {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw CUError(.invalidParams, "Parent path '\(sanitizePathForError(parent))' is not a directory.")
            }
        }
    }

    /// Atomically write `data` to `rawPath` using `O_NOFOLLOW` + `fstat` regular-file verification + rename.
    public static func writeFileSafe(
        data: Data,
        to rawPath: String,
        mode: mode_t = 0o600,
        allowedRoots: [String]? = nil
    ) throws {
        let validated = try validateWritePath(rawPath, allowedRoots: allowedRoots)
        try ensureSafeParentDir(for: validated, mode: 0o700)
        // Re-check destination immediately before staging to shrink TOCTOU window.
        try assertNoSymlinkComponents(validated)
        let tmp = "\(validated).tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
        let fd = Darwin.open(tmp, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW | O_EXCL, mode)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to open temporary file for '\(sanitizePathForError(validated))'.")
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tmp)
            throw CUError(.invalidParams, "Temporary write handle for '\(sanitizePathForError(validated))' is not a regular file.")
        }
        var writeOK = true
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                if n <= 0 {
                    writeOK = false
                    break
                }
                written += n
            }
        }
        _ = Darwin.fchmod(fd, mode)
        _ = Darwin.close(fd)
        guard writeOK else {
            _ = Darwin.unlink(tmp)
            throw CUError(.actionFailed, "Short write for '\(sanitizePathForError(validated))'.")
        }
        if Darwin.rename(tmp, validated) != 0 {
            _ = Darwin.unlink(tmp)
            throw CUError(.actionFailed, "Atomic rename failed for '\(sanitizePathForError(validated))'.")
        }
    }
}

/// Lightweight per-phase latency collector with optional OTLP-compatible JSONL span export
/// enabled when `TANDEM_OTEL_LOG=<path> (legacy: AGY_CU_OTEL_LOG)` is set (inspired by `block/goose` native OTel).
public final class PhaseTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let startTime: CFAbsoluteTime
    private var phasesMs: [String: Double] = [:]

    public init() {
        self.startTime = CFAbsoluteTimeGetCurrent()
    }

    public func record(_ phase: String, durationMs: Double) {
        let rounded = (durationMs * 100.0).rounded() / 100.0
        lock.lock()
        phasesMs[phase] = rounded
        lock.unlock()
    }

    public func measure<T>(_ phase: String, _ block: () throws -> T) rethrows -> T {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { record(phase, durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0) }
        return try block()
    }

    public func snapshot() -> [String: Double] {
        let total = ((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0 * 100.0).rounded() / 100.0
        lock.lock()
        var out = phasesMs
        lock.unlock()
        out["total"] = total
        return out
    }

    public static func emitOTelSpan(
        tool: String,
        ok: Bool,
        phasesMs: [String: Double],
        errorCode: String? = nil,
        logPath: String? = TandemEnv.get("TANDEM_OTEL_LOG", legacy: "AGY_CU_OTEL_LOG")
    ) {
        guard let rawPath = logPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
            return
        }
        let parent = (rawPath as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var span: [String: Any] = [
            "trace_id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "span_id": String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased(),
            "name": "tandem.\(tool)",
            "status": ok ? "OK" : "ERROR",
            "ts": ISO8601DateFormatter().string(from: Date()),
            "attributes": phasesMs
        ]
        if let ec = errorCode { span["error_code"] = ec }
        let line = JSONCodec.stringify(span) + "\n"
        guard let data = line.data(using: .utf8) else { return }
        let fd = Darwin.open(rawPath, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        data.withUnsafeBytes { buf in
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}

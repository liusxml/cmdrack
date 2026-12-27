import Darwin
import Foundation
import System

/// Append-only, redacted, `0o600` JSONL audit log store protected by `AdvisoryFileLock`
/// and explicit `ELOOP` symlink rejection across log, directory, lock, and rotation paths.
public struct MCPAuditLogStore: Sendable {
    public static let maxAuditEntryBytes = 4096
    public static let maxAuditLogFileBytes = 5 * 1024 * 1024
    private static let auditLockFileName = ".mcp.jsonl.lock"

    public let paths: AppPaths
    public let maxAuditFileBytes: Int

    public init(paths: AppPaths = .live(), maxAuditFileBytes: Int = MCPAuditLogStore.maxAuditLogFileBytes) {
        self.paths = paths
        self.maxAuditFileBytes = max(Self.maxAuditEntryBytes, maxAuditFileBytes)
    }

    /// Appends a single redacted `< 4 KB` JSONL audit entry to `paths.mcpLogFileURL` (`0o600`).
    /// Validates/encodes before touching disk, serializes rotate + append under `AdvisoryFileLock`,
    /// repairs missing trailing LF, and enforces `0o700` dir / `0o600` file permissions.
    public func append(_ entry: MCPLogEntry) throws(RackError) {
        let lineData = try Self.encodeRedactedAuditLine(entry, maxBytes: Self.maxAuditEntryBytes)
        try ensureSecureLogsDirectory()

        let lockURL = paths.logsDirURL.appendingPathComponent(Self.auditLockFileName, isDirectory: false)
        try AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) in
            try rotateLocked()

            let logURL = paths.mcpLogFileURL
            let status = try inspectRejectingSymlinkOrELOOP(at: logURL)
            if status.exists {
                if status.permissions != 0o600 {
                    try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: logURL.path)
                }
                if try needsLeadingNewlineSeparator(at: logURL) {
                    try appendBytesMappingELOOP(Data([0x0A]), to: logURL)
                }
            }
            try appendBytesMappingELOOP(lineData, to: logURL)
        }
    }

    /// Rotates/truncates `paths.mcpLogFileURL` when its size exceeds `maxAuditFileBytes`,
    /// retaining trailing complete JSONL entries atomically via `0o600` temp-file replacement.
    public func rotateIfNeeded() throws(RackError) {
        guard (try inspectRejectingSymlinkOrELOOP(at: paths.mcpLogFileURL)).exists else { return }
        try ensureSecureLogsDirectory()
        let lockURL = paths.logsDirURL.appendingPathComponent(Self.auditLockFileName, isDirectory: false)
        try AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) in
            try rotateLocked()
        }
    }

    /// Reads up to `limit` trailing `MCPLogEntry` records from `paths.mcpLogFileURL`,
    /// opening with `O_NOFOLLOW` so symlink swaps fail with `RackError.configSymlinkDetected`.
    /// Splits strictly on LF (`0x0A`) bytes so literal `U+2028`/`U+2029` stay intact.
    public func readEntries(limit: Int = 200) throws(RackError) -> [MCPLogEntry] {
        guard limit > 0, let rawData = try readFileNoFollow(at: paths.mcpLogFileURL), !rawData.isEmpty else {
            return []
        }

        let decoder = ActionPlan.makeJSONDecoder()
        var parsed: [MCPLogEntry] = []
        for rawLine in rawData.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let trimmed = Self.trimASCIIWhitespace(rawLine)
            guard !trimmed.isEmpty else { continue }
            if let entry = try? decoder.decode(MCPLogEntry.self, from: Data(trimmed)) {
                parsed.append(entry)
            }
        }
        return parsed.count <= limit ? parsed : Array(parsed.suffix(limit))
    }

    // MARK: - Internal Helpers

    private func ensureSecureLogsDirectory() throws(RackError) {
        let dirURL = paths.logsDirURL
        let status = try inspectRejectingSymlinkOrELOOP(at: dirURL)
        if status.exists {
            let isDirectory: Bool
            do {
                isDirectory = try dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            } catch {
                throw .ioError(path: dirURL.path, detail: error.localizedDescription)
            }
            guard isDirectory else {
                throw .ioError(path: dirURL.path, detail: "Expected a directory at logs path.")
            }
            if status.permissions != 0o700 {
                try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: dirURL.path)
            }
            return
        }

        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: dirURL.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: dirURL.path)
    }

    private func rotateLocked() throws(RackError) {
        let logURL = paths.mcpLogFileURL
        guard (try inspectRejectingSymlinkOrELOOP(at: logURL)).exists else { return }

        let fileSize: Int
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
            fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }
        guard fileSize > maxAuditFileBytes, let existingData = try readFileNoFollow(at: logURL) else { return }

        let retainedBudget = max(Self.maxAuditEntryBytes, maxAuditFileBytes / 2)
        let retainedData = Self.extractTrailingCompleteLines(from: existingData, maxBytes: retainedBudget)
        _ = try inspectRejectingSymlinkOrELOOP(at: logURL)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: logURL.path,
            permissions: 0o600,
            contents: retainedData
        )
    }

    private func needsLeadingNewlineSeparator(at logURL: URL) throws(RackError) -> Bool {
        guard let fd = try openReadOnlyNoFollow(at: logURL) else { return false }
        defer { try? fd.close() }
        do {
            let endOffset = try fd.seek(offset: 0, from: .end)
            guard endOffset > 0 else { return false }
            try fd.seek(offset: endOffset - 1, from: .start)
            let handle = FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false)
            guard let lastData = try handle.read(upToCount: 1), let lastByte = lastData.first else {
                return false
            }
            return lastByte != 0x0A
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }
    }

    private func readFileNoFollow(at url: URL) throws(RackError) -> Data? {
        guard let fd = try openReadOnlyNoFollow(at: url) else { return nil }
        defer { try? fd.close() }
        do {
            let handle = FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false)
            return try handle.readToEnd() ?? Data()
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private func openReadOnlyNoFollow(at url: URL) throws(RackError) -> FileDescriptor? {
        do {
            return try FileDescriptor.open(
                FilePath(url.path),
                .readOnly,
                options: [.noFollow, .closeOnExec],
                retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .noSuchFileOrDirectory {
            return nil
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            throw symlinkError(at: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private func inspectRejectingSymlinkOrELOOP(at url: URL) throws(RackError) -> UnsafeDarwinBridge.SymlinkStatus {
        let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        if status.exists, status.isSymlink {
            throw symlinkError(at: url)
        }
        return status
    }

    private func appendBytesMappingELOOP(_ data: Data, to url: URL) throws(RackError) {
        do throws(RackError) {
            try UnsafeDarwinBridge.appendBytesAtomically(data, toPath: url.path, permissions: 0o600)
        } catch let error {
            let status = UnsafeDarwinBridge.inspectPath(url.path)
            if status.exists, status.isSymlink {
                throw symlinkError(at: url)
            }
            throw error
        }
    }

    private func symlinkError(at url: URL) -> RackError {
        let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
        return .configSymlinkDetected(path: url.path, target: target)
    }

    internal static func redactedEntry(
        _ entry: MCPLogEntry,
        summaryOverride: String? = nil,
        truncated: Bool? = nil
    ) -> MCPLogEntry {
        let cleanSummary = CredentialRedactor.redact(summaryOverride ?? entry.summary)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return MCPLogEntry(
            timestamp: entry.timestamp,
            correlationID: entry.correlationID,
            tool: CredentialRedactor.redact(entry.tool),
            ok: entry.ok,
            durationMS: entry.durationMS,
            truncated: truncated ?? entry.truncated,
            summary: cleanSummary,
            errorCode: entry.errorCode.map(CredentialRedactor.redact)
        )
    }

    /// Encodes a redacted `MCPLogEntry` as a single UTF-8 JSON line (`...\n`) strictly `< maxBytes`.
    internal static func encodeRedactedAuditLine(_ entry: MCPLogEntry, maxBytes: Int) throws(RackError) -> Data {
        let encoder = ActionPlan.makeJSONEncoder()
        let baseEntry = redactedEntry(entry)

        func encodeLine(_ candidate: MCPLogEntry) throws(RackError) -> Data {
            do {
                var data = try encoder.encode(candidate)
                data.append(0x0A)
                return data
            } catch {
                throw .jsonDecodeFailed(source: "MCPLogEntry", detail: error.localizedDescription)
            }
        }

        let initial = try encodeLine(baseEntry)
        if initial.count < maxBytes { return initial }

        let summaryChars = Array(baseEntry.summary)
        var low = 0
        var high = summaryChars.count
        var bestData: Data?

        while low <= high {
            let mid = (low + high) / 2
            let trimmedSummary =
                mid == 0
                ? ""
                : (mid < summaryChars.count ? String(summaryChars.prefix(mid)) + "…" : baseEntry.summary)
            let candidate = MCPLogEntry(
                timestamp: baseEntry.timestamp,
                correlationID: baseEntry.correlationID,
                tool: baseEntry.tool,
                ok: baseEntry.ok,
                durationMS: baseEntry.durationMS,
                truncated: true,
                summary: trimmedSummary,
                errorCode: baseEntry.errorCode
            )
            let encoded = try encodeLine(candidate)
            if encoded.count < maxBytes {
                bestData = encoded
                low = mid + 1
            } else if mid == 0 {
                break
            } else {
                high = mid - 1
            }
        }

        if let bestData { return bestData }
        throw .jsonDecodeFailed(
            source: "MCPLogEntry",
            detail: "Serialized audit entry exceeds maximum line budget of \(maxBytes) bytes."
        )
    }

    internal static func extractTrailingCompleteLines(from data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        guard maxBytes > 0 else { return Data() }

        let tailStart = data.index(data.endIndex, offsetBy: -maxBytes)
        if tailStart > data.startIndex, data[data.index(before: tailStart)] == 0x0A {
            return Data(data[tailStart...])
        }
        guard let firstNewline = data[tailStart...].firstIndex(of: 0x0A) else { return Data() }
        let nextIndex = data.index(after: firstNewline)
        return nextIndex < data.endIndex ? Data(data[nextIndex...]) : Data()
    }

    private static func trimASCIIWhitespace(_ slice: Data.SubSequence) -> Data.SubSequence {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, isASCIIWhitespaceByte(slice[start]) { start = slice.index(after: start) }
        while end > start, isASCIIWhitespaceByte(slice[slice.index(before: end)]) { end = slice.index(before: end) }
        return slice[start..<end]
    }

    private static func isASCIIWhitespaceByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }
}

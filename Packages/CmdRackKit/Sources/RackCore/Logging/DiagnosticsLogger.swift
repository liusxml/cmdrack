import Darwin
public import Foundation
import OSLog
import System
import os

public enum DiagnosticLogLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case debug
    case info
    case notice
    case warning
    case error
    case fault
}

public struct ExportedOSLogEntry: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let subsystem: String
    public let category: String
    public let level: String
    public let message: String

    public init(timestamp: Date, subsystem: String, category: String, level: String, message: String) {
        self.timestamp = timestamp
        self.subsystem = subsystem
        self.category = category
        self.level = level
        self.message = message
    }
}

public struct SanitizedDiagnosticArchive: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let generatedAt: Date
    public let appVersion: String
    public let processRole: ProcessRole
    public let correlationID: UUID
    public let subsystem: String
    public let osLogEntries: [ExportedOSLogEntry]
    public let osLogCollectionNote: String?
    public let mcpAuditTail: [MCPLogEntry]
    public let additionalSummaries: [String: String]
    public let mcpAuditCollectionNote: String?

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case appVersion = "app_version"
        case processRole = "process_role"
        case correlationID = "correlation_id"
        case subsystem
        case osLogEntries = "os_log_entries"
        case osLogCollectionNote = "os_log_collection_note"
        case mcpAuditTail = "mcp_audit_tail"
        case additionalSummaries = "additional_summaries"
        case mcpAuditCollectionNote = "mcp_audit_collection_note"
    }

    public init(
        schemaVersion: Int = SanitizedDiagnosticArchive.currentSchemaVersion,
        generatedAt: Date = Date(),
        appVersion: String = RackCoreInfo.version,
        processRole: ProcessRole,
        correlationID: UUID,
        subsystem: String,
        osLogEntries: [ExportedOSLogEntry],
        osLogCollectionNote: String? = nil,
        mcpAuditTail: [MCPLogEntry],
        additionalSummaries: [String: String],
        mcpAuditCollectionNote: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.appVersion = appVersion
        self.processRole = processRole
        self.correlationID = correlationID
        self.subsystem = subsystem
        self.osLogEntries = osLogEntries
        self.osLogCollectionNote = osLogCollectionNote
        self.mcpAuditTail = mcpAuditTail
        self.additionalSummaries = additionalSummaries
        self.mcpAuditCollectionNote = mcpAuditCollectionNote
    }
}

/// Unified `OSLog` + redacted `mcp.jsonl` audit logger and diagnostic archive exporter.
public struct DiagnosticsLogger: Sendable {
    public static let guiSubsystem = "com.chonkybird.cmdrack"
    public static let cliSubsystem = "com.chonkybird.cmdrack.cli"
    public static let maxAuditEntryBytes = 4096
    public static let maxAuditLogFileBytes = 5 * 1024 * 1024
    public static let defaultOSLogLookbackSeconds: TimeInterval = 3600
    public static let defaultMaxExportedOSLogEntries = 500
    private static let auditLockFileName = ".mcp.jsonl.lock"

    public let processRole: ProcessRole
    public let correlationID: UUID
    public let category: String
    public let paths: AppPaths
    public let subsystem: String
    public let maxAuditFileBytes: Int

    private let logger: os.Logger

    public init(
        processRole: ProcessRole,
        correlationID: UUID = UUID(),
        category: String = "general",
        paths: AppPaths = .live(),
        maxAuditFileBytes: Int = DiagnosticsLogger.maxAuditLogFileBytes
    ) {
        self.processRole = processRole
        self.correlationID = correlationID
        self.category = category
        self.paths = paths
        self.maxAuditFileBytes = max(Self.maxAuditEntryBytes, maxAuditFileBytes)

        let resolvedSubsystem = Self.subsystem(for: processRole)
        self.subsystem = resolvedSubsystem
        self.logger = os.Logger(subsystem: resolvedSubsystem, category: category)
    }

    public static func subsystem(for role: ProcessRole) -> String {
        switch role {
        case .gui:
            guiSubsystem
        case .cli, .mcp:
            cliSubsystem
        }
    }

    public func withCorrelationID(_ newCorrelationID: UUID, category: String? = nil) -> DiagnosticsLogger {
        DiagnosticsLogger(
            processRole: processRole,
            correlationID: newCorrelationID,
            category: category ?? self.category,
            paths: paths,
            maxAuditFileBytes: maxAuditFileBytes
        )
    }

    // MARK: - OSLog Emission

    /// Formats a log payload with `correlation_id` and full credential redaction.
    public func formatMessage(_ message: String) -> String {
        let sanitized = CredentialRedactor.redact(message)
        return "[correlation_id=\(correlationID.uuidString.lowercased())] \(sanitized)"
    }

    public func log(_ level: DiagnosticLogLevel, _ message: String) {
        let cid = correlationID.uuidString.lowercased()
        let sanitized = CredentialRedactor.redact(message)
        switch level {
        case .debug:
            logger.debug("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        case .info:
            logger.info("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        case .notice:
            logger.notice("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        case .warning:
            logger.warning("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        case .error:
            logger.error("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        case .fault:
            logger.fault("[correlation_id=\(cid, privacy: .public)] \(sanitized, privacy: .private)")
        }
    }

    public func debug(_ message: String) {
        log(.debug, message)
    }

    public func info(_ message: String) {
        log(.info, message)
    }

    public func notice(_ message: String) {
        log(.notice, message)
    }

    public func warning(_ message: String) {
        log(.warning, message)
    }

    public func error(_ message: String) {
        log(.error, message)
    }

    public func fault(_ message: String) {
        log(.fault, message)
    }

    // MARK: - MCP JSONL Audit Log

    /// Appends a single redacted `< 4 KB` JSONL audit entry to `paths.mcpLogFileURL` (`0o600`),
    /// validating/encoding before touching disk, serializing rotate + append under a sidecar `flock`,
    /// repairing missing trailing LF, and enforcing `0o700` dir / `0o600` file permissions.
    public func appendMCPAuditEntry(_ entry: MCPLogEntry) throws(RackError) {
        let lineData = try Self.encodeRedactedAuditLine(entry, maxBytes: Self.maxAuditEntryBytes)
        try ensureSecureLogsDirectory()

        try withAuditLogLock { () throws(RackError) in
            try rotateMCPAuditLogLocked()

            let logURL = paths.mcpLogFileURL
            let status = UnsafeDarwinBridge.inspectPath(logURL.path)
            if status.exists {
                if status.isSymlink {
                    let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: logURL.path)) ?? "<unknown>"
                    throw .configSymlinkDetected(path: logURL.path, target: target)
                }
                if status.permissions != 0o600 {
                    try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: logURL.path)
                }
                if try needsLeadingNewlineSeparator(at: logURL) {
                    try UnsafeDarwinBridge.appendBytesAtomically(
                        Data([0x0A]),
                        toPath: logURL.path,
                        permissions: 0o600
                    )
                }
            }

            try UnsafeDarwinBridge.appendBytesAtomically(
                lineData,
                toPath: logURL.path,
                permissions: 0o600
            )
        }
    }

    /// Rotates/truncates `paths.mcpLogFileURL` when its size exceeds `maxAuditFileBytes`,
    /// retaining trailing complete JSONL entries atomically via `0o600` temp-file replacement
    /// under the cross-process sidecar lock.
    public func rotateMCPAuditLogIfNeeded() throws(RackError) {
        let logURL = paths.mcpLogFileURL
        let status = UnsafeDarwinBridge.inspectPath(logURL.path)
        guard status.exists else { return }

        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: logURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: logURL.path, target: target)
        }

        try ensureSecureLogsDirectory()
        try withAuditLogLock { () throws(RackError) in
            try rotateMCPAuditLogLocked()
        }
    }

    /// Reads up to `limit` trailing `MCPLogEntry` records from `paths.mcpLogFileURL`.
    /// Splits strictly on LF (`0x0A`) bytes so literal `U+2028`/`U+2029` inside JSON strings stay intact.
    /// Missing files return `[]`; malformed or truncated lines are skipped cleanly.
    public func readMCPAuditEntries(limit: Int = 200) throws(RackError) -> [MCPLogEntry] {
        guard limit > 0 else { return [] }

        let logURL = paths.mcpLogFileURL
        let status = UnsafeDarwinBridge.inspectPath(logURL.path)
        guard status.exists else { return [] }

        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: logURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: logURL.path, target: target)
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: logURL)
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }

        guard !rawData.isEmpty else { return [] }

        let decoder = ActionPlan.makeJSONDecoder()
        var parsed: [MCPLogEntry] = []

        for rawLine in rawData.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let trimmed = Self.trimASCIIWhitespace(rawLine)
            guard !trimmed.isEmpty else { continue }
            if let entry = try? decoder.decode(MCPLogEntry.self, from: Data(trimmed)) {
                parsed.append(entry)
            }
        }

        if parsed.count <= limit {
            return parsed
        }
        return Array(parsed.suffix(limit))
    }

    // MARK: - Diagnostic Archive Export

    /// Exports recent process `OSLog` entries, redacted `mcp.jsonl` tail, and redacted
    /// `additionalSummaries` (redacting both keys and values without silent collision drops)
    /// to `destinationURL` atomically with `0o600` permissions.
    @discardableResult
    public func exportSanitizedDiagnosticArchive(
        to destinationURL: URL,
        additionalSummaries: [String: String] = [:],
        lookbackSeconds: TimeInterval = DiagnosticsLogger.defaultOSLogLookbackSeconds,
        mcpTailLimit: Int = 200
    ) throws(RackError) -> URL {
        let destStatus = UnsafeDarwinBridge.inspectPath(destinationURL.path)
        if destStatus.exists, destStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: destinationURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: destinationURL.path, target: target)
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }

        let (osLogEntries, osLogNote) = Self.collectCurrentProcessOSLogs(
            lookbackSeconds: lookbackSeconds,
            maxEntries: Self.defaultMaxExportedOSLogEntries
        )

        let redactedMCPEntries: [MCPLogEntry]
        let mcpAuditNote: String?
        do {
            let rawMCPEntries = try readMCPAuditEntries(limit: mcpTailLimit)
            redactedMCPEntries = rawMCPEntries.map { Self.redactedEntry($0) }
            mcpAuditNote = nil
        } catch {
            redactedMCPEntries = []
            let detail = CredentialRedactor.redact(error.errorDescription ?? error.code)
            mcpAuditNote = "MCP audit log unavailable: \(detail)"
        }

        let redactedSummaries = Self.redactSummaryDictionary(additionalSummaries)

        let archive = SanitizedDiagnosticArchive(
            processRole: processRole,
            correlationID: correlationID,
            subsystem: subsystem,
            osLogEntries: osLogEntries,
            osLogCollectionNote: osLogNote,
            mcpAuditTail: redactedMCPEntries,
            additionalSummaries: redactedSummaries,
            mcpAuditCollectionNote: mcpAuditNote
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let payload: Data
        do {
            payload = try encoder.encode(archive)
        } catch {
            throw .jsonDecodeFailed(source: "SanitizedDiagnosticArchive", detail: error.localizedDescription)
        }

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: destinationURL.path,
            permissions: 0o600,
            contents: payload
        )
        return destinationURL
    }

    // MARK: - Internal / Private Helpers

    private func ensureSecureLogsDirectory() throws(RackError) {
        let dirURL = paths.logsDirURL
        let status = UnsafeDarwinBridge.inspectPath(dirURL.path)
        if status.exists {
            if status.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: dirURL.path)) ?? "<unknown>"
                throw .configSymlinkDetected(path: dirURL.path, target: target)
            }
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

    private func withAuditLogLock<T>(_ body: () throws(RackError) -> T) throws(RackError) -> T {
        let lockURL = paths.logsDirURL.appendingPathComponent(Self.auditLockFileName, isDirectory: false)
        let lockStatus = UnsafeDarwinBridge.inspectPath(lockURL.path)
        if lockStatus.exists, lockStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: lockURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: lockURL.path, target: target)
        }

        let fd: FileDescriptor
        do {
            // Atomically open and acquire a BSD exclusive advisory lock (`O_EXLOCK`, equivalent to
            // `flock(fd, LOCK_EX)` on the open file description) with `EINTR` retry and zero `unsafe`.
            let lockOptions: FileDescriptor.OpenOptions = [
                .create,
                .noFollow,
                .closeOnExec,
                FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK),
            ]
            fd = try FileDescriptor.open(
                FilePath(lockURL.path),
                .readWrite,
                options: lockOptions,
                permissions: [.ownerReadWrite],
                retryOnInterrupt: true
            )
        } catch {
            throw .ioError(path: lockURL.path, detail: error.localizedDescription)
        }

        defer {
            try? fd.close()
        }

        return try body()
    }

    private func rotateMCPAuditLogLocked() throws(RackError) {
        let logURL = paths.mcpLogFileURL
        let status = UnsafeDarwinBridge.inspectPath(logURL.path)
        guard status.exists else { return }

        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: logURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: logURL.path, target: target)
        }

        let fileSize: Int
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
            fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }

        guard fileSize > maxAuditFileBytes else { return }

        let existingData: Data
        do {
            existingData = try Data(contentsOf: logURL)
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }

        let retainedBudget = max(Self.maxAuditEntryBytes, maxAuditFileBytes / 2)
        let retainedData = Self.extractTrailingCompleteLines(from: existingData, maxBytes: retainedBudget)

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: logURL.path,
            permissions: 0o600,
            contents: retainedData
        )
    }

    private func needsLeadingNewlineSeparator(at logURL: URL) throws(RackError) -> Bool {
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }

        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else { return false }

        do {
            let handle = try FileHandle(forReadingFrom: logURL)
            defer { try? handle.close() }
            try handle.seek(toOffset: fileSize - 1)
            guard let lastData = try handle.read(upToCount: 1), let lastByte = lastData.first else {
                return false
            }
            return lastByte != 0x0A
        } catch {
            throw .ioError(path: logURL.path, detail: error.localizedDescription)
        }
    }

    internal static func redactSummaryDictionary(_ summaries: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(summaries.count)
        for key in summaries.keys.sorted() {
            guard let value = summaries[key] else { continue }
            let baseKey = CredentialRedactor.redact(key)
            let redactedValue = CredentialRedactor.redact(value)
            var targetKey = baseKey
            if result[targetKey] != nil {
                var suffix = 2
                while result["\(baseKey) (\(suffix))"] != nil {
                    suffix += 1
                }
                targetKey = "\(baseKey) (\(suffix))"
            }
            result[targetKey] = redactedValue
        }
        return result
    }

    internal static func redactedEntry(_ entry: MCPLogEntry, summaryOverride: String? = nil, truncated: Bool? = nil)
        -> MCPLogEntry
    {
        let rawSummary = summaryOverride ?? entry.summary
        let cleanSummary = CredentialRedactor.redact(rawSummary)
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
                data.append(0x0A)  // '\n'
                return data
            } catch {
                throw .jsonDecodeFailed(source: "MCPLogEntry", detail: error.localizedDescription)
            }
        }

        let initial = try encodeLine(baseEntry)
        if initial.count < maxBytes {
            return initial
        }

        let summaryChars = Array(baseEntry.summary)
        var low = 0
        var high = summaryChars.count
        var bestData: Data?

        while low <= high {
            let mid = (low + high) / 2
            let trimmedSummary: String =
                if mid == 0 {
                    ""
                } else if mid < summaryChars.count {
                    String(summaryChars.prefix(mid)) + "…"
                } else {
                    baseEntry.summary
                }
            let candidateEntry = MCPLogEntry(
                timestamp: baseEntry.timestamp,
                correlationID: baseEntry.correlationID,
                tool: baseEntry.tool,
                ok: baseEntry.ok,
                durationMS: baseEntry.durationMS,
                truncated: true,
                summary: trimmedSummary,
                errorCode: baseEntry.errorCode
            )
            let encoded = try encodeLine(candidateEntry)
            if encoded.count < maxBytes {
                bestData = encoded
                low = mid + 1
            } else {
                if mid == 0 {
                    break
                }
                high = mid - 1
            }
        }

        if let bestData {
            return bestData
        }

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
        let tailSlice = data[tailStart...]
        guard let firstNewline = tailSlice.firstIndex(of: 0x0A) else {
            return Data()
        }
        let nextIndex = data.index(after: firstNewline)
        guard nextIndex < data.endIndex else {
            return Data()
        }
        return Data(data[nextIndex...])
    }

    private static func trimASCIIWhitespace(_ slice: Data.SubSequence) -> Data.SubSequence {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, isASCIIWhitespaceByte(slice[start]) {
            start = slice.index(after: start)
        }
        while end > start, isASCIIWhitespaceByte(slice[slice.index(before: end)]) {
            end = slice.index(before: end)
        }
        return slice[start..<end]
    }

    private static func isASCIIWhitespaceByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    private static func collectCurrentProcessOSLogs(
        lookbackSeconds: TimeInterval,
        maxEntries: Int
    ) -> ([ExportedOSLogEntry], String?) {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let startDate = Date().addingTimeInterval(-max(1, lookbackSeconds))
            let position = store.position(date: startDate)
            let predicate = NSPredicate(
                format: "subsystem == %@ OR subsystem == %@",
                guiSubsystem,
                cliSubsystem
            )
            let entries = try store.getEntries(at: position, matching: predicate)
            var collected: [ExportedOSLogEntry] = []

            for entry in entries {
                guard let logEntry = entry as? OSLogEntryLog else { continue }
                collected.append(
                    ExportedOSLogEntry(
                        timestamp: logEntry.date,
                        subsystem: logEntry.subsystem,
                        category: logEntry.category,
                        level: levelName(logEntry.level),
                        message: CredentialRedactor.redact(logEntry.composedMessage)
                    )
                )
            }

            if collected.count > maxEntries {
                return (Array(collected.suffix(maxEntries)), nil)
            }
            return (collected, nil)
        } catch {
            return ([], "OSLogStore unavailable: \(CredentialRedactor.redact(error.localizedDescription))")
        }
    }

    private static func levelName(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .undefined:
            "undefined"
        case .debug:
            "debug"
        case .info:
            "info"
        case .notice:
            "notice"
        case .error:
            "error"
        case .fault:
            "fault"
        @unknown default:
            "unknown"
        }
    }
}

public import Foundation
import OSLog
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
    public static let maxAuditEntryBytes = MCPAuditLogStore.maxAuditEntryBytes
    public static let maxAuditLogFileBytes = MCPAuditLogStore.maxAuditLogFileBytes
    public static let defaultOSLogLookbackSeconds: TimeInterval = 3600
    public static let defaultMaxExportedOSLogEntries = 500

    public let processRole: ProcessRole
    public let correlationID: UUID
    public let category: String
    public let paths: AppPaths
    public let subsystem: String
    public let maxAuditFileBytes: Int

    private let logger: os.Logger
    private let auditLogStore: MCPAuditLogStore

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
        let resolvedMaxBytes = max(Self.maxAuditEntryBytes, maxAuditFileBytes)
        self.maxAuditFileBytes = resolvedMaxBytes

        let resolvedSubsystem = Self.subsystem(for: processRole)
        self.subsystem = resolvedSubsystem
        self.logger = os.Logger(subsystem: resolvedSubsystem, category: category)
        self.auditLogStore = MCPAuditLogStore(paths: paths, maxAuditFileBytes: resolvedMaxBytes)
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

    /// Appends a single redacted `< 4 KB` JSONL audit entry via `MCPAuditLogStore`.
    public func appendMCPAuditEntry(_ entry: MCPLogEntry) throws(RackError) {
        try auditLogStore.append(entry)
    }

    /// Rotates/truncates `paths.mcpLogFileURL` when its size exceeds `maxAuditFileBytes`.
    public func rotateMCPAuditLogIfNeeded() throws(RackError) {
        try auditLogStore.rotateIfNeeded()
    }

    /// Reads up to `limit` trailing `MCPLogEntry` records from `paths.mcpLogFileURL`.
    public func readMCPAuditEntries(limit: Int = 200) throws(RackError) -> [MCPLogEntry] {
        try auditLogStore.readEntries(limit: limit)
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

    internal static func redactedEntry(
        _ entry: MCPLogEntry,
        summaryOverride: String? = nil,
        truncated: Bool? = nil
    ) -> MCPLogEntry {
        MCPAuditLogStore.redactedEntry(entry, summaryOverride: summaryOverride, truncated: truncated)
    }

    internal static func encodeRedactedAuditLine(_ entry: MCPLogEntry, maxBytes: Int) throws(RackError) -> Data {
        try MCPAuditLogStore.encodeRedactedAuditLine(entry, maxBytes: maxBytes)
    }

    internal static func extractTrailingCompleteLines(from data: Data, maxBytes: Int) -> Data {
        MCPAuditLogStore.extractTrailingCompleteLines(from: data, maxBytes: maxBytes)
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

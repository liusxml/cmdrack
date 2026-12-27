public import Foundation

// MARK: - Core Enumerations

public enum ProcessRole: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case gui
    case cli
    case mcp
}

public enum PackageKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case formula
    case cask
}

public enum EngineKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case brew
    case vfox
}

public enum PlanActionKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case install
    case upgrade
    case uninstall
    case switchSDK = "switch_sdk"
}

public enum PlanSource: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case cli
    case mcp
}

public enum LaunchAliasOrigin: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case autoCask
    case manual
}

public enum ShellEntryKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case env
    case alias
    case presetInit
}

public enum ProxyMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case disabled
    case system
    case manual
}

public enum UIViewMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case recommended
    case advanced
}

public enum DiagnosticSource: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case brewVulns = "brew_vulns"
    case brewDoctor = "brew_doctor"
    case vfoxDoctor = "vfox_doctor"
}

public enum SyncSource: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case brewFormula = "brew_formula"
    case brewCask = "brew_cask"
    case brewPackages = "brew_packages"
    case brewAdvisories = "brew_advisories"
    case vfoxRegistry = "vfox_registry"
    case brewInstalled = "brew_installed"
}

public enum CLIExitCode: Int32, Sendable, Equatable, Hashable {
    case success = 0
    case generalError = 1
    case validationError = 2
    case dependencyMissing = 3
}

// MARK: - Unified CLI / MCP Response Envelope

public struct CLIErrorPayload: Codable, Sendable, Equatable {
    public let code: String
    public let message: String
    public let recovery: String?

    public init(code: String, message: String, recovery: String? = nil) {
        self.code = code
        self.message = message
        self.recovery = recovery
    }

    public init(error: RackError) {
        self.code = error.code
        self.message = error.errorDescription ?? error.code
        self.recovery = error.recoverySuggestion
    }
}

public struct CLIResponseEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    public let ok: Bool
    public let correlationID: UUID
    public let stale: Bool
    public let catalogReady: Bool
    public let degraded: Bool
    public let truncated: Bool
    public let data: Payload?
    public let error: CLIErrorPayload?

    public enum CodingKeys: String, CodingKey {
        case ok
        case correlationID = "correlation_id"
        case stale
        case catalogReady = "catalog_ready"
        case degraded
        case truncated
        case data
        case error
    }

    public init(
        ok: Bool,
        correlationID: UUID = UUID(),
        stale: Bool = false,
        catalogReady: Bool = true,
        degraded: Bool = false,
        truncated: Bool = false,
        data: Payload? = nil,
        error: CLIErrorPayload? = nil
    ) {
        self.ok = ok
        self.correlationID = correlationID
        self.stale = stale
        self.catalogReady = catalogReady
        self.degraded = degraded
        self.truncated = truncated
        self.data = data
        self.error = error
    }
}

extension CLIResponseEnvelope: Equatable where Payload: Equatable {}

public enum ResponseBudgetEnforcer: Sendable {
    public static let maxResponseBytes = 8192

    /// Serializes a list-based CLI/MCP response envelope while guaranteeing valid UTF-8 JSON
    /// strictly `<= maxBytes` by trimming trailing items before encoding and setting `truncated = true`.
    public static func encodeListWithinBudget<Item: Codable & Sendable, Container: Codable & Sendable>(
        items: [Item],
        maxBytes: Int = ResponseBudgetEnforcer.maxResponseBytes,
        correlationID: UUID = UUID(),
        stale: Bool = false,
        catalogReady: Bool = true,
        degraded: Bool = false,
        initiallyTruncated: Bool = false,
        wrap: ([Item]) -> Container
    ) throws(RackError) -> Data {
        let encoder = ActionPlan.makeJSONEncoder()

        func encode(count: Int, truncated: Bool) throws(RackError) -> Data {
            let envelope = CLIResponseEnvelope(
                ok: true,
                correlationID: correlationID,
                stale: stale,
                catalogReady: catalogReady,
                degraded: degraded,
                truncated: truncated,
                data: wrap(Array(items.prefix(count))),
                error: nil
            )
            do {
                return try encoder.encode(envelope)
            } catch {
                throw .jsonDecodeFailed(source: "CLIResponseEnvelope", detail: error.localizedDescription)
            }
        }

        let fullData = try encode(count: items.count, truncated: initiallyTruncated)
        if fullData.count <= maxBytes {
            return fullData
        }

        var low = 0
        var high = max(0, items.count - 1)
        var bestData: Data?

        while low <= high {
            let mid = (low + high) / 2
            let candidate = try encode(count: mid, truncated: true)
            if candidate.count <= maxBytes {
                bestData = candidate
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
            source: "CLIResponseEnvelope",
            detail: "Serialized response exceeds maximum budget of \(maxBytes) bytes even with an empty item list."
        )
    }
}

public struct MCPLogEntry: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let correlationID: UUID
    public let tool: String
    public let ok: Bool
    public let durationMS: Int
    public let truncated: Bool
    public let summary: String
    public let errorCode: String?

    public enum CodingKeys: String, CodingKey {
        case timestamp
        case correlationID = "correlation_id"
        case tool
        case ok
        case durationMS = "duration_ms"
        case truncated
        case summary
        case errorCode = "error_code"
    }

    public init(
        timestamp: Date = Date(),
        correlationID: UUID,
        tool: String,
        ok: Bool,
        durationMS: Int,
        truncated: Bool = false,
        summary: String,
        errorCode: String? = nil
    ) {
        self.timestamp = timestamp
        self.correlationID = correlationID
        self.tool = tool
        self.ok = ok
        self.durationMS = durationMS
        self.truncated = truncated
        self.summary = summary
        self.errorCode = errorCode
    }
}

// MARK: - Domain Events

public struct CaskInventoryChanged: Codable, Sendable, Equatable {
    public let installedTokens: [String]
    public let uninstalledTokens: [String]
    public let upgradedTokens: [String]
    public let timestamp: Date

    public init(
        installedTokens: [String] = [],
        uninstalledTokens: [String] = [],
        upgradedTokens: [String] = [],
        timestamp: Date = Date()
    ) {
        self.installedTokens = installedTokens
        self.uninstalledTokens = uninstalledTokens
        self.upgradedTokens = upgradedTokens
        self.timestamp = timestamp
    }
}

public struct ActiveTaskSnapshot: Codable, Sendable, Equatable {
    public let taskID: UUID
    public let engine: EngineKind
    public let title: String
    public let target: String?
    public let requiresElevation: Bool
    public let startedAt: Date

    public init(
        taskID: UUID = UUID(),
        engine: EngineKind,
        title: String,
        target: String? = nil,
        requiresElevation: Bool = false,
        startedAt: Date = Date()
    ) {
        self.taskID = taskID
        self.engine = engine
        self.title = title
        self.target = target
        self.requiresElevation = requiresElevation
        self.startedAt = startedAt
    }
}

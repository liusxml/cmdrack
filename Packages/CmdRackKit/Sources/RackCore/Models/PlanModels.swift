public import Foundation

// MARK: - Pure-Intent ActionPlan

public struct PlanOperation: Codable, Sendable, Equatable {
    public let engine: EngineKind
    public let action: PlanActionKind
    public let target: String
    public let version: String?
    public let projectPath: String?
    public let packageKind: PackageKind?

    public enum CodingKeys: String, CodingKey {
        case engine
        case action
        case target
        case version
        case projectPath = "project_path"
        case packageKind = "package_kind"
    }

    public init(
        engine: EngineKind,
        action: PlanActionKind,
        target: String,
        version: String? = nil,
        projectPath: String? = nil,
        packageKind: PackageKind? = nil
    ) {
        self.engine = engine
        self.action = action
        self.target = target
        self.version = version
        self.projectPath = projectPath
        self.packageKind = packageKind
    }

    /// Validates that a package/SDK target conforms strictly to the pure-intent charset
    /// (`^[A-Za-z0-9._@/+:-]+$`), rejects leading hyphens (preventing CLI flag injection),
    /// and rejects parent-directory traversal (`..`).
    public static func isValidTarget(_ target: String) -> Bool {
        guard !target.isEmpty, target.count <= 128 else { return false }
        guard !target.hasPrefix("-"), !target.contains("..") else { return false }
        for scalar in target.unicodeScalars {
            let value = scalar.value
            let isAlphaNum =
                (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
            let isAllowedPunctuation =
                scalar == "." || scalar == "_" || scalar == "@"
                || scalar == "/" || scalar == "+" || scalar == ":" || scalar == "-"
            if !isAlphaNum && !isAllowedPunctuation {
                return false
            }
        }
        return true
    }

    public var hasValidTarget: Bool {
        Self.isValidTarget(target)
    }
}

public struct ActionPlan: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let defaultTTLSeconds: TimeInterval = 30 * 60

    public let schemaVersion: Int
    public let planID: UUID
    public let createdAt: Date
    public let expiresAt: Date
    public let source: PlanSource
    public let operations: [PlanOperation]

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case planID = "plan_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case source
        case operations
    }

    public init(
        schemaVersion: Int = ActionPlan.currentSchemaVersion,
        planID: UUID = UUID(),
        createdAt: Date = Date(),
        expiresAt: Date? = nil,
        source: PlanSource,
        operations: [PlanOperation]
    ) {
        self.schemaVersion = schemaVersion
        self.planID = planID
        self.createdAt = createdAt
        self.expiresAt = expiresAt ?? createdAt.addingTimeInterval(Self.defaultTTLSeconds)
        self.source = source
        self.operations = operations
    }

    public var deepLinkString: String {
        "\(RackCoreInfo.urlScheme)://review-plan/\(planID.uuidString.lowercased())"
    }

    public func isExpired(at referenceDate: Date = Date()) -> Bool {
        referenceDate > expiresAt
    }

    public static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

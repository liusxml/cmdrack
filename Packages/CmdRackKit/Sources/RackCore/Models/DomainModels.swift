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

// MARK: - vfox 1.1.1 Available Version DTOs (Phase 0 Locked)

public struct VfoxAvailableVersionDTO: Codable, Sendable, Equatable {
    public let version: String
    public let note: String?
    public let addition: [VfoxAdditionDTO]?

    public init(version: String, note: String? = nil, addition: [VfoxAdditionDTO]? = nil) {
        self.version = version
        self.note = note
        self.addition = addition
    }
}

public struct VfoxAdditionDTO: Codable, Sendable, Equatable {
    public let name: String
    public let version: String?
    public let url: String?
    public let headers: [String: String]?
    public let note: String?
    public let sha256: String?
    public let sha512: String?
    public let sha1: String?
    public let md5: String?

    public init(
        name: String,
        version: String? = nil,
        url: String? = nil,
        headers: [String: String]? = nil,
        note: String? = nil,
        sha256: String? = nil,
        sha512: String? = nil,
        sha1: String? = nil,
        md5: String? = nil
    ) {
        self.name = name
        self.version = version
        self.url = url
        self.headers = headers
        self.note = note
        self.sha256 = sha256
        self.sha512 = sha512
        self.sha1 = sha1
        self.md5 = md5
    }
}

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

// MARK: - Persistent State & Catalog Models

public struct ProxyConfig: Codable, Sendable, Equatable {
    public let mode: ProxyMode
    public let httpProxy: String?
    public let httpsProxy: String?
    public let allProxy: String?
    public let noProxy: String?

    public init(
        mode: ProxyMode,
        httpProxy: String? = nil,
        httpsProxy: String? = nil,
        allProxy: String? = nil,
        noProxy: String? = nil
    ) {
        self.mode = mode
        self.httpProxy = httpProxy
        self.httpsProxy = httpsProxy
        self.allProxy = allProxy
        self.noProxy = noProxy
    }
}

public struct LaunchAlias: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let alias: String
    public let targetPath: String
    public let bundleID: String?
    public let caskToken: String?
    public let origin: LaunchAliasOrigin
    public let enabled: Bool
    public let syncTerminalFunc: Bool
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        alias: String,
        targetPath: String,
        bundleID: String? = nil,
        caskToken: String? = nil,
        origin: LaunchAliasOrigin,
        enabled: Bool = true,
        syncTerminalFunc: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.alias = alias
        self.targetPath = targetPath
        self.bundleID = bundleID
        self.caskToken = caskToken
        self.origin = origin
        self.enabled = enabled
        self.syncTerminalFunc = syncTerminalFunc
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct InstalledAppRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let bundleID: String?
    public let version: String?

    public init(name: String, path: String, bundleID: String? = nil, version: String? = nil) {
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.version = version
    }
}

public struct ShellEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: ShellEntryKind
    public let name: String
    public let value: String
    public let presetID: String?
    public let enabled: Bool
    public let sortOrder: Int

    public init(
        id: String = UUID().uuidString,
        kind: ShellEntryKind,
        name: String,
        value: String,
        presetID: String? = nil,
        enabled: Bool = true,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.value = value
        self.presetID = presetID
        self.enabled = enabled
        self.sortOrder = sortOrder
    }
}

public struct RecentProjectRecord: Codable, Sendable, Equatable {
    public let path: String
    public let lastOpenedAt: Date

    public init(path: String, lastOpenedAt: Date = Date()) {
        self.path = path
        self.lastOpenedAt = lastOpenedAt
    }
}

public struct BrewCatalogRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: PackageKind
    public let token: String
    public let fullName: String
    public let displayName: String
    public let aliasesText: String
    public let oldnamesText: String
    public let desc: String
    public let version: String
    public let versionScheme: Int
    public let revision: Int
    public let tap: String
    public let runtimeOwner: String?
    public let hasPkgArtifact: Bool
    public let hasService: Bool
    public let kegOnly: Bool
    public let autoUpdates: Bool
    public let deprecated: Bool
    public let disabled: Bool

    public init(
        kind: PackageKind,
        token: String,
        fullName: String? = nil,
        displayName: String? = nil,
        aliasesText: String = "",
        oldnamesText: String = "",
        desc: String = "",
        version: String = "",
        versionScheme: Int = 0,
        revision: Int = 0,
        tap: String? = nil,
        runtimeOwner: String? = nil,
        hasPkgArtifact: Bool = false,
        hasService: Bool = false,
        kegOnly: Bool = false,
        autoUpdates: Bool = false,
        deprecated: Bool = false,
        disabled: Bool = false
    ) {
        let normalizedTap = BrewPackageID.normalizeTap(tap, for: kind)
        self.id = BrewPackageID.canonical(kind: kind, token: token, tap: normalizedTap)
        self.kind = kind
        self.token = token
        self.fullName = fullName ?? token
        self.displayName = displayName ?? token
        self.aliasesText = aliasesText
        self.oldnamesText = oldnamesText
        self.desc = desc
        self.version = version
        self.versionScheme = versionScheme
        self.revision = revision
        self.tap = normalizedTap
        self.runtimeOwner = runtimeOwner
        self.hasPkgArtifact = hasPkgArtifact
        self.hasService = hasService
        self.kegOnly = kegOnly
        self.autoUpdates = autoUpdates
        self.deprecated = deprecated
        self.disabled = disabled
    }
}

public struct BrewSearchResult: Codable, Sendable, Equatable, Identifiable {
    public var id: String { record.id }
    public let record: BrewCatalogRecord
    public let installedVersion: String?
    public let outdated: Bool
    public let pinned: Bool
    public let pinnedVersion: String?
    public let installedOnRequest: Bool?
    public let hasService: Bool
    public let kegOnly: Bool
    public let autoUpdates: Bool
    public let rankTier: Int
    public let score: Double

    public init(
        record: BrewCatalogRecord,
        installedVersion: String? = nil,
        outdated: Bool = false,
        pinned: Bool = false,
        pinnedVersion: String? = nil,
        installedOnRequest: Bool? = nil,
        hasService: Bool = false,
        kegOnly: Bool = false,
        autoUpdates: Bool = false,
        rankTier: Int = 2,
        score: Double = 0
    ) {
        self.record = record
        self.installedVersion = installedVersion
        self.outdated = outdated
        self.pinned = pinned
        self.pinnedVersion = pinnedVersion
        self.installedOnRequest = installedOnRequest
        self.hasService = hasService
        self.kegOnly = kegOnly
        self.autoUpdates = autoUpdates
        self.rankTier = rankTier
        self.score = score
    }

    public var isInstalled: Bool {
        installedVersion != nil
    }
}

public struct InstalledInventoryRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: PackageKind
    public let token: String
    public let tap: String
    public let installedVersion: String
    public let outdated: Bool
    public let pinned: Bool
    public let pinnedVersion: String?
    public let installedOnRequest: Bool?
    public let hasService: Bool
    public let kegOnly: Bool
    public let autoUpdates: Bool
    public let appPaths: [String]
    public let updatedAt: Date

    public init(
        kind: PackageKind,
        token: String,
        tap: String,
        installedVersion: String,
        outdated: Bool = false,
        pinned: Bool = false,
        pinnedVersion: String? = nil,
        installedOnRequest: Bool? = nil,
        hasService: Bool = false,
        kegOnly: Bool = false,
        autoUpdates: Bool = false,
        appPaths: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = BrewPackageID.canonical(kind: kind, token: token, tap: tap)
        self.kind = kind
        self.token = token
        self.tap = tap
        self.installedVersion = installedVersion
        self.outdated = outdated
        self.pinned = pinned
        self.pinnedVersion = pinnedVersion
        self.installedOnRequest = installedOnRequest
        self.hasService = hasService
        self.kegOnly = kegOnly
        self.autoUpdates = autoUpdates
        self.appPaths = appPaths
        self.updatedAt = updatedAt
    }
}

public struct VfoxPluginRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let homepage: String
    public let manifestURL: String
    public let registryURL: String
    public let updatedAt: Date

    public init(
        name: String,
        description: String = "",
        homepage: String = "",
        manifestURL: String = "",
        registryURL: String,
        updatedAt: Date = Date()
    ) {
        self.name = name
        self.description = description
        self.homepage = homepage
        self.manifestURL = manifestURL
        self.registryURL = registryURL
        self.updatedAt = updatedAt
    }
}

public struct VfoxVersionsCacheRecord: Codable, Sendable, Equatable {
    public static let defaultTTLSeconds = 43200

    public let cacheKey: String
    public let pluginName: String
    public let versions: [VfoxAvailableVersionDTO]
    public let fetchedAt: Date
    public let ttlSeconds: Int

    public init(
        cacheKey: String,
        pluginName: String,
        versions: [VfoxAvailableVersionDTO],
        fetchedAt: Date = Date(),
        ttlSeconds: Int = VfoxVersionsCacheRecord.defaultTTLSeconds
    ) {
        self.cacheKey = cacheKey
        self.pluginName = pluginName
        self.versions = versions
        self.fetchedAt = fetchedAt
        self.ttlSeconds = ttlSeconds
    }

    public func isFresh(at referenceDate: Date = Date()) -> Bool {
        referenceDate.timeIntervalSince(fetchedAt) <= TimeInterval(ttlSeconds)
    }

    public static func makeCacheKey(
        pluginName: String,
        pluginFingerprint: String,
        registryURL: String
    ) -> String {
        "\(pluginName)|\(pluginFingerprint)|\(registryURL)"
    }
}

public struct DiagnosticSnapshot: Codable, Sendable, Equatable {
    public let source: DiagnosticSource
    public let payloadJSON: String
    public let ok: Bool
    public let updatedAt: Date

    public init(source: DiagnosticSource, payloadJSON: String, ok: Bool, updatedAt: Date = Date()) {
        self.source = source
        self.payloadJSON = payloadJSON
        self.ok = ok
        self.updatedAt = updatedAt
    }
}

public struct SyncStateRecord: Codable, Sendable, Equatable {
    public let source: SyncSource
    public let endpointURL: String
    public let etag: String?
    public let lastOKAt: Date?
    public let lastError: String?
    public let durationMS: Int?
    public let recordCount: Int
    public let schemaFallbackUsed: Bool

    public init(
        source: SyncSource,
        endpointURL: String = "",
        etag: String? = nil,
        lastOKAt: Date? = nil,
        lastError: String? = nil,
        durationMS: Int? = nil,
        recordCount: Int = 0,
        schemaFallbackUsed: Bool = false
    ) {
        self.source = source
        self.endpointURL = endpointURL
        self.etag = etag
        self.lastOKAt = lastOKAt
        self.lastError = lastError
        self.durationMS = durationMS
        self.recordCount = recordCount
        self.schemaFallbackUsed = schemaFallbackUsed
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

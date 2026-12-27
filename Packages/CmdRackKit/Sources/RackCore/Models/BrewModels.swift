public import Foundation

// MARK: - Homebrew Catalog & Inventory Models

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

// MARK: - Diagnostics & Sync State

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

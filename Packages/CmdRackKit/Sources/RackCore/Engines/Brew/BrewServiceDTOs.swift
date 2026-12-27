import Foundation

// MARK: - BrewService Models

public enum BrewCatalogSyncOutcome: String, Codable, Sendable, Equatable {
    case updated
    case notModified = "not_modified"
    case skippedCooldown = "skipped_cooldown"
}

public struct BrewCatalogSourceSyncResult: Codable, Sendable, Equatable {
    public let source: SyncSource
    public let endpointURL: String
    public let outcome: BrewCatalogSyncOutcome
    public let recordCount: Int
    public let etag: String?
    public let durationMS: Int

    public init(
        source: SyncSource,
        endpointURL: String,
        outcome: BrewCatalogSyncOutcome,
        recordCount: Int,
        etag: String? = nil,
        durationMS: Int
    ) {
        self.source = source
        self.endpointURL = endpointURL
        self.outcome = outcome
        self.recordCount = recordCount
        self.etag = etag
        self.durationMS = durationMS
    }
}

public struct BrewCatalogSyncReport: Codable, Sendable, Equatable {
    public let apiDomain: String
    public let cask: BrewCatalogSourceSyncResult
    public let formula: BrewCatalogSourceSyncResult
    public let durationMS: Int

    public init(
        apiDomain: String,
        cask: BrewCatalogSourceSyncResult,
        formula: BrewCatalogSourceSyncResult,
        durationMS: Int
    ) {
        self.apiDomain = apiDomain
        self.cask = cask
        self.formula = formula
        self.durationMS = durationMS
    }
}

public struct BrewPackageDetail: Codable, Sendable, Equatable {
    public let kind: PackageKind
    public let token: String
    public let fullName: String
    public let displayName: String
    public let desc: String
    public let homepage: String
    public let version: String
    public let tap: String
    public let installedVersions: [String]
    public let outdated: Bool
    public let pinned: Bool
    public let pinnedVersion: String?
    public let installedOnRequest: Bool?
    public let hasService: Bool
    public let kegOnly: Bool
    public let autoUpdates: Bool
    public let dependencies: [String]
    public let caveats: String?
    public let appPaths: [String]
    public let hasPkgArtifact: Bool
    public let requiresElevation: Bool
    public let deprecated: Bool
    public let disabled: Bool

    public init(
        kind: PackageKind,
        token: String,
        fullName: String,
        displayName: String,
        desc: String = "",
        homepage: String = "",
        version: String = "",
        tap: String,
        installedVersions: [String] = [],
        outdated: Bool = false,
        pinned: Bool = false,
        pinnedVersion: String? = nil,
        installedOnRequest: Bool? = nil,
        hasService: Bool = false,
        kegOnly: Bool = false,
        autoUpdates: Bool = false,
        dependencies: [String] = [],
        caveats: String? = nil,
        appPaths: [String] = [],
        hasPkgArtifact: Bool = false,
        requiresElevation: Bool = false,
        deprecated: Bool = false,
        disabled: Bool = false
    ) {
        self.kind = kind
        self.token = token
        self.fullName = fullName
        self.displayName = displayName
        self.desc = desc
        self.homepage = homepage
        self.version = version
        self.tap = tap
        self.installedVersions = installedVersions
        self.outdated = outdated
        self.pinned = pinned
        self.pinnedVersion = pinnedVersion
        self.installedOnRequest = installedOnRequest
        self.hasService = hasService
        self.kegOnly = kegOnly
        self.autoUpdates = autoUpdates
        self.dependencies = dependencies
        self.caveats = caveats
        self.appPaths = appPaths
        self.hasPkgArtifact = hasPkgArtifact
        self.requiresElevation = requiresElevation
        self.deprecated = deprecated
        self.disabled = disabled
    }
}

public struct BrewOutdatedFormula: Codable, Sendable, Equatable {
    public let name: String
    public let installedVersions: [String]
    public let currentVersion: String
    public let pinned: Bool
    public let pinnedVersion: String?

    public enum CodingKeys: String, CodingKey {
        case name
        case installedVersions = "installed_versions"
        case currentVersion = "current_version"
        case pinned
        case pinnedVersion = "pinned_version"
    }

    public init(
        name: String,
        installedVersions: [String],
        currentVersion: String,
        pinned: Bool = false,
        pinnedVersion: String? = nil
    ) {
        self.name = name
        self.installedVersions = installedVersions
        self.currentVersion = currentVersion
        self.pinned = pinned
        self.pinnedVersion = pinnedVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.installedVersions = try container.decodeIfPresent([String].self, forKey: .installedVersions) ?? []
        self.currentVersion = try container.decodeIfPresent(String.self, forKey: .currentVersion) ?? ""
        self.pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        self.pinnedVersion = try container.decodeIfPresent(String.self, forKey: .pinnedVersion)
    }
}

public struct BrewOutdatedCask: Codable, Sendable, Equatable {
    public let name: String
    public let installedVersions: [String]
    public let currentVersion: String

    public enum CodingKeys: String, CodingKey {
        case name
        case installedVersions = "installed_versions"
        case currentVersion = "current_version"
    }

    public init(name: String, installedVersions: [String], currentVersion: String) {
        self.name = name
        self.installedVersions = installedVersions
        self.currentVersion = currentVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        if let array = try? container.decode([String].self, forKey: .installedVersions) {
            self.installedVersions = array
        } else if let single = try? container.decode(String.self, forKey: .installedVersions) {
            self.installedVersions = [single]
        } else {
            self.installedVersions = []
        }
        self.currentVersion = try container.decodeIfPresent(String.self, forKey: .currentVersion) ?? ""
    }
}

public struct BrewOutdatedSummary: Codable, Sendable, Equatable {
    public let formulae: [BrewOutdatedFormula]
    public let casks: [BrewOutdatedCask]

    public init(formulae: [BrewOutdatedFormula] = [], casks: [BrewOutdatedCask] = []) {
        self.formulae = formulae
        self.casks = casks
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formulae = try container.decodeIfPresent([BrewOutdatedFormula].self, forKey: .formulae) ?? []
        self.casks = try container.decodeIfPresent([BrewOutdatedCask].self, forKey: .casks) ?? []
    }

    public var totalCount: Int {
        formulae.count + casks.count
    }
}

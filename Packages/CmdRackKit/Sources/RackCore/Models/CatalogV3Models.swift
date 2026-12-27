public import Foundation

/// Canonical 3-segment package key helper (`kind:tap_lowercased/token_lowercased`) preventing
/// collisions between `homebrew/core`, `homebrew/cask`, and third-party taps.
public enum BrewPackageID: Sendable {
    public static let defaultFormulaTap = "homebrew/core"
    public static let defaultCaskTap = "homebrew/cask"

    public static func defaultTap(for kind: PackageKind) -> String {
        kind == .cask ? defaultCaskTap : defaultFormulaTap
    }

    public static func normalizeTap(_ tap: String?, for kind: PackageKind) -> String {
        let trimmed = tap?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return trimmed.isEmpty ? defaultTap(for: kind) : trimmed
    }

    /// Computes `"\(kind.rawValue):\(normalizedTap)/\(normalizedToken)"`.
    /// When `token` already contains `"/"` (tap-qualified), avoids double-prefixing the tap.
    public static func canonical(kind: PackageKind, token: String, tap: String? = nil) -> String {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmedToken.contains("/") {
            return "\(kind.rawValue):\(trimmedToken)"
        }
        let normalizedTap = normalizeTap(tap, for: kind)
        return "\(kind.rawValue):\(normalizedTap)/\(trimmedToken)"
    }
}

public struct BrewCatalogDetailRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let homepage: String?
    public let license: String?
    public let caveats: String?
    public let kegOnlyReasonJSON: String?
    public let dependenciesJSON: String?
    public let buildDependenciesJSON: String?
    public let conflictsJSON: String?
    public let urlsJSON: String?
    public let patchesResolvesJSON: String?
    public let tapGitHead: String?
    public let rubySourcePath: String?
    public let rubySourceSHA256: String?
    public let serviceMetaJSON: String?
    public let caskArtifactsJSON: String?

    public init(
        id: String,
        homepage: String? = nil,
        license: String? = nil,
        caveats: String? = nil,
        kegOnlyReasonJSON: String? = nil,
        dependenciesJSON: String? = nil,
        buildDependenciesJSON: String? = nil,
        conflictsJSON: String? = nil,
        urlsJSON: String? = nil,
        patchesResolvesJSON: String? = nil,
        tapGitHead: String? = nil,
        rubySourcePath: String? = nil,
        rubySourceSHA256: String? = nil,
        serviceMetaJSON: String? = nil,
        caskArtifactsJSON: String? = nil
    ) {
        self.id = id
        self.homepage = homepage
        self.license = license
        self.caveats = caveats
        self.kegOnlyReasonJSON = kegOnlyReasonJSON
        self.dependenciesJSON = dependenciesJSON
        self.buildDependenciesJSON = buildDependenciesJSON
        self.conflictsJSON = conflictsJSON
        self.urlsJSON = urlsJSON
        self.patchesResolvesJSON = patchesResolvesJSON
        self.tapGitHead = tapGitHead
        self.rubySourcePath = rubySourcePath
        self.rubySourceSHA256 = rubySourceSHA256
        self.serviceMetaJSON = serviceMetaJSON
        self.caskArtifactsJSON = caskArtifactsJSON
    }
}

public struct InstalledDepEdge: Codable, Sendable, Equatable, Hashable {
    public let parentID: String
    public let depToken: String
    public let depKind: PackageKind
    public let declaredDirectly: Bool

    public init(
        parentID: String,
        depToken: String,
        depKind: PackageKind = .formula,
        declaredDirectly: Bool = true
    ) {
        self.parentID = parentID
        self.depToken = depToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.depKind = depKind
        self.declaredDirectly = declaredDirectly
    }
}

public struct BrewAdvisoryRecord: Codable, Sendable, Equatable {
    public let formulaName: String
    public let vulnID: String
    public let payloadJSON: String

    public init(formulaName: String, vulnID: String, payloadJSON: String) {
        self.formulaName = formulaName
        self.vulnID = vulnID
        self.payloadJSON = payloadJSON
    }
}

public struct BrewExecutableRecord: Codable, Sendable, Equatable {
    public let executable: String
    public let formulaToken: String

    public init(executable: String, formulaToken: String) {
        self.executable = executable
        self.formulaToken = formulaToken
    }
}

public struct OSVCacheRecord: Codable, Sendable, Equatable {
    public let vulnID: String
    public let modified: String
    public let payloadJSON: String
    public let fetchedAt: Date

    public init(vulnID: String, modified: String, payloadJSON: String, fetchedAt: Date = Date()) {
        self.vulnID = vulnID
        self.modified = modified
        self.payloadJSON = payloadJSON
        self.fetchedAt = fetchedAt
    }
}

public struct VfoxInstalledSDKRecord: Codable, Sendable, Equatable {
    public let sdk: String
    public let version: String
    public let alias: String?
    public let scope: String?
    public let path: String

    public init(sdk: String, version: String, alias: String? = nil, scope: String? = nil, path: String) {
        self.sdk = sdk
        self.version = version
        self.alias = alias
        self.scope = scope
        self.path = path
    }
}

public struct EnvironmentSnapshotRecord: Codable, Sendable, Equatable {
    public let key: String
    public let fingerprint: String
    public let payloadJSON: String
    public let updatedAt: Date

    public init(key: String, fingerprint: String, payloadJSON: String, updatedAt: Date = Date()) {
        self.key = key
        self.fingerprint = fingerprint
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

public struct VfoxPendingGlobalRecord: Codable, Sendable, Equatable {
    public let pluginName: String
    public let version: String
    public let updatedAt: Date

    public init(pluginName: String, version: String, updatedAt: Date = Date()) {
        self.pluginName = pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.version = version
        self.updatedAt = updatedAt
    }
}

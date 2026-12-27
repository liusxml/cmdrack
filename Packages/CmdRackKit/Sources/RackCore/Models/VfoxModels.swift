public import Foundation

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

// MARK: - vfox Plugin & Versions Cache Models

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

// MARK: - vfox Plugin Provenance Models

public enum VfoxPluginSourceKind: String, Codable, Sendable, Equatable {
    case official
    case custom
}

public struct VfoxPluginProvenanceRecord: Codable, Sendable, Equatable {
    public let pluginName: String
    public let sourceKind: VfoxPluginSourceKind
    public let sourceURL: String?
    public let trustedTreeSHA256: String?
    public let verifiedAt: Date

    public init(
        pluginName: String,
        sourceKind: VfoxPluginSourceKind,
        sourceURL: String? = nil,
        trustedTreeSHA256: String? = nil,
        verifiedAt: Date = Date()
    ) {
        self.pluginName = pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.sourceKind = sourceKind
        self.sourceURL = sourceURL
        self.trustedTreeSHA256 = trustedTreeSHA256
        self.verifiedAt = verifiedAt
    }
}

/// Abstract provenance store so `state.db` v2 (`vfox_plugin_provenance`) plugs in cleanly
/// without coupling `VfoxProvenanceVerifier` to `DatabaseManager` or `Storage/` to `Engines/`.
public protocol VfoxProvenanceStoring: Sendable {
    func record(for pluginName: String) throws(RackError) -> VfoxPluginProvenanceRecord?
    func upsert(_ record: VfoxPluginProvenanceRecord) throws(RackError)
    func delete(pluginName: String) throws(RackError)
    func allRecords() throws(RackError) -> [VfoxPluginProvenanceRecord]
}

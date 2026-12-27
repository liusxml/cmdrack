public import Foundation

// MARK: - VfoxService Models

public struct VfoxConfigSnapshot: Codable, Sendable, Equatable {
    public let rawEntries: [String: String]
    public let registryAddress: String
    public let sdkPath: String?
    public let pathMode: String?
    public let legacyVersionFileEnabled: Bool
    public let legacyVersionFileStrategy: String?
    public let cacheAvailableHookDuration: String?
    public let proxyEnabled: Bool
    public let proxyURL: String?

    public init(
        rawEntries: [String: String],
        registryAddress: String = VfoxService.defaultRegistryAddress,
        sdkPath: String? = nil,
        pathMode: String? = nil,
        legacyVersionFileEnabled: Bool = false,
        legacyVersionFileStrategy: String? = nil,
        cacheAvailableHookDuration: String? = nil,
        proxyEnabled: Bool = false,
        proxyURL: String? = nil
    ) {
        self.rawEntries = rawEntries
        self.registryAddress = registryAddress
        self.sdkPath = sdkPath
        self.pathMode = pathMode
        self.legacyVersionFileEnabled = legacyVersionFileEnabled
        self.legacyVersionFileStrategy = legacyVersionFileStrategy
        self.cacheAvailableHookDuration = cacheAvailableHookDuration
        self.proxyEnabled = proxyEnabled
        self.proxyURL = proxyURL
    }
}

public enum VfoxPluginSyncOutcome: String, Codable, Sendable, Equatable {
    case updated
    case notModified = "not_modified"
    case fallbackCLI = "fallback_cli"
}

public struct VfoxPluginCatalogSyncResult: Codable, Sendable, Equatable {
    public let endpointURL: String
    public let outcome: VfoxPluginSyncOutcome
    public let recordCount: Int
    public let etag: String?
    public let usedCLIFallback: Bool
    public let durationMS: Int

    public init(
        endpointURL: String,
        outcome: VfoxPluginSyncOutcome,
        recordCount: Int,
        etag: String? = nil,
        usedCLIFallback: Bool = false,
        durationMS: Int
    ) {
        self.endpointURL = endpointURL
        self.outcome = outcome
        self.recordCount = recordCount
        self.etag = etag
        self.usedCLIFallback = usedCLIFallback
        self.durationMS = durationMS
    }
}

public struct VfoxAvailableVersionsResult: Sendable, Equatable {
    public let plugin: String
    public let versions: [VfoxAvailableVersionDTO]
    public let fromCache: Bool
    public let isStale: Bool
    public let skippedBackgroundAutoRefresh: Bool
    public let fetchedAt: Date?
    public let fallbackError: RackError?

    public init(
        plugin: String,
        versions: [VfoxAvailableVersionDTO],
        fromCache: Bool,
        isStale: Bool,
        skippedBackgroundAutoRefresh: Bool = false,
        fetchedAt: Date? = nil,
        fallbackError: RackError? = nil
    ) {
        self.plugin = plugin
        self.versions = versions
        self.fromCache = fromCache
        self.isStale = isStale
        self.skippedBackgroundAutoRefresh = skippedBackgroundAutoRefresh
        self.fetchedAt = fetchedAt
        self.fallbackError = fallbackError
    }
}

public struct VfoxCurrentSDK: Codable, Sendable, Equatable {
    public let sdk: String
    public let required: String?
    public let scope: String?
    public let installed: Bool
    public let active: String?

    public init(
        sdk: String,
        required: String? = nil,
        scope: String? = nil,
        installed: Bool,
        active: String? = nil
    ) {
        self.sdk = sdk
        self.required = required
        self.scope = scope
        self.installed = installed
        self.active = active
    }
}

public struct VfoxPluginInfo: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let homepage: String
    public let installPath: String
    public let description: String

    public init(
        name: String,
        version: String = "",
        homepage: String = "",
        installPath: String = "",
        description: String = ""
    ) {
        self.name = name
        self.version = version
        self.homepage = homepage
        self.installPath = installPath
        self.description = description
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        self.homepage = try container.decodeIfPresent(String.self, forKey: .homepage) ?? ""
        self.installPath = try container.decodeIfPresent(String.self, forKey: .installPath) ?? ""
        self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
    }
}

public struct VfoxDoctorFinding: Codable, Sendable, Equatable {
    public let id: String
    public let severity: String
    public let message: String
    public let detail: String?
    public let detailFields: [String: String]?

    public enum CodingKeys: String, CodingKey {
        case id
        case severity
        case message
        case detail
        case detailFields = "detail_fields"
    }

    public init(
        id: String,
        severity: String,
        message: String,
        detail: String? = nil,
        detailFields: [String: String]? = nil
    ) {
        self.id = id
        self.severity = severity
        self.message = message
        self.detailFields = detailFields
        if let detail {
            self.detail = detail
        } else if let detailFields, !detailFields.isEmpty {
            self.detail = Self.formatDetailFields(detailFields)
        } else {
            self.detail = nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.severity = try container.decode(String.self, forKey: .severity)
        self.message = try container.decode(String.self, forKey: .message)
        let explicitFields = try container.decodeIfPresent([String: String].self, forKey: .detailFields)

        if let rawDetailValue = try container.decodeIfPresent(JSONValue.self, forKey: .detail) {
            switch rawDetailValue {
            case .null:
                self.detailFields = explicitFields
                self.detail = explicitFields.flatMap { $0.isEmpty ? nil : Self.formatDetailFields($0) }
            case let .string(text):
                self.detail = text
                self.detailFields = explicitFields
            case let .object(dict):
                var flattened: [String: String] = [:]
                for (key, value) in dict {
                    flattened[key] = Self.stringifyJSONValue(value)
                }
                self.detailFields = flattened
                self.detail = flattened.isEmpty ? nil : Self.formatDetailFields(flattened)
            default:
                self.detail = Self.stringifyJSONValue(rawDetailValue)
                self.detailFields = explicitFields
            }
        } else {
            self.detailFields = explicitFields
            self.detail = explicitFields.flatMap { $0.isEmpty ? nil : Self.formatDetailFields($0) }
        }
    }

    private static func formatDetailFields(_ fields: [String: String]) -> String {
        fields.keys.sorted().map { key in
            "\(key)=\(fields[key] ?? "")"
        }.joined(separator: ", ")
    }

    private static func stringifyJSONValue(_ value: JSONValue) -> String {
        switch value {
        case let .string(str):
            str
        case let .bool(flag):
            flag ? "true" : "false"
        case let .number(num):
            if num.isFinite, num.rounded(.towardZero) == num,
                num >= Double(Int64.min), num < Double(Int64.max)
            {
                String(Int64(num))
            } else {
                String(num)
            }
        case .null:
            "null"
        case let .array(items):
            "[" + items.map(stringifyJSONValue).joined(separator: ", ") + "]"
        case let .object(dict):
            "{" + dict.keys.sorted().map { "\($0): \(stringifyJSONValue(dict[$0] ?? .null))" }.joined(separator: ", ")
                + "}"
        }
    }
}

public struct VfoxDoctorReport: Codable, Sendable, Equatable {
    public let ok: Bool
    public let findings: [VfoxDoctorFinding]
    public let updatedAt: Date

    public init(ok: Bool, findings: [VfoxDoctorFinding] = [], updatedAt: Date = Date()) {
        self.ok = ok
        self.findings = findings
        self.updatedAt = updatedAt
    }

    /// True when any finding reports missing/unmanaged SDK receipts addressable by `vfox doctor --adopt`.
    public var hasAdoptableReceipts: Bool {
        findings.contains { finding in
            let idLower = finding.id.lowercased()
            let messageLower = finding.message.lowercased()
            return idLower.contains("receipt")
                || idLower.contains("adopt")
                || idLower.contains("unmanaged")
                || messageLower.contains("receipt")
                || messageLower.contains("--adopt")
        }
    }
}

public struct VfoxBatchCommandResult: Sendable, Equatable {
    public let arguments: [String]
    public let wasCancelled: Bool
    public let durationMS: Int

    public init(arguments: [String], wasCancelled: Bool = false, durationMS: Int = 0) {
        self.arguments = arguments
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
    }
}

public struct VfoxLocalSDKEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { plugin }
    public let plugin: String
    public let pluginDirectoryPath: String?
    public let installedVersions: [String]
    public let activeVersion: String?
    public let requiredVersion: String?
    public let activeScope: String?
    public let isCustomSource: Bool

    public init(
        plugin: String,
        pluginDirectoryPath: String? = nil,
        installedVersions: [String] = [],
        activeVersion: String? = nil,
        requiredVersion: String? = nil,
        activeScope: String? = nil,
        isCustomSource: Bool = false
    ) {
        self.plugin = plugin
        self.pluginDirectoryPath = pluginDirectoryPath
        self.installedVersions = installedVersions
        self.activeVersion = activeVersion
        self.requiredVersion = requiredVersion
        self.activeScope = activeScope
        self.isCustomSource = isCustomSource
    }
}

public enum VfoxInstallChainStep: String, Codable, Sendable, Equatable {
    case addPlugin = "add_plugin"
    case installVersion = "install_version"
    case setGlobalDefault = "set_global_default"
}

public struct VfoxInstallChainResult: Sendable, Equatable {
    public let plugin: String
    public let version: String
    public let completedSteps: [VfoxInstallChainStep]
    public let didAddPlugin: Bool
    public let didSetGlobalDefault: Bool
    public let wasCancelled: Bool

    public init(
        plugin: String,
        version: String,
        completedSteps: [VfoxInstallChainStep],
        didAddPlugin: Bool,
        didSetGlobalDefault: Bool,
        wasCancelled: Bool = false
    ) {
        self.plugin = plugin
        self.version = version
        self.completedSteps = completedSteps
        self.didAddPlugin = didAddPlugin
        self.didSetGlobalDefault = didSetGlobalDefault
        self.wasCancelled = wasCancelled
    }
}

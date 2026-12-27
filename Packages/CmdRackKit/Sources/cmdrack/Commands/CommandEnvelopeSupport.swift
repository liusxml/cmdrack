import Foundation
import RackCore

// MARK: - Shared DTOs for CLI & MCP JSON Envelopes

struct EncodedEnvelopeResult: Sendable {
    let data: Data
    let ok: Bool
    let catalogReady: Bool
    let degraded: Bool
    let stale: Bool
    let truncated: Bool
    let summary: String
    let errorCode: String?

    var utf8String: String {
        String(decoding: data, as: UTF8.self)
    }
}

struct HomebrewStatusSummary: Codable, Sendable, Equatable {
    let status: HomebrewProbeStatus
    let version: String?
    let prefixWritable: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case version
        case prefixWritable = "prefix_writable"
    }
}

struct VfoxStatusSummary: Codable, Sendable, Equatable {
    let installed: Bool
    let version: String?
}

struct XcodeCLTStatusSummary: Codable, Sendable, Equatable {
    let installed: Bool
    let developerDirectory: String?

    enum CodingKeys: String, CodingKey {
        case installed
        case developerDirectory = "developer_directory"
    }
}

struct ProxyStatusSummary: Codable, Sendable, Equatable {
    let mode: ProxyMode
    let brewEnvConfigured: Bool
    let vfoxProxyEnabled: Bool
    let systemOverrideWarningCount: Int
    let systemEnvTakesPriority: Bool

    enum CodingKeys: String, CodingKey {
        case mode
        case brewEnvConfigured = "brew_env_configured"
        case vfoxProxyEnabled = "vfox_proxy_enabled"
        case systemOverrideWarningCount = "system_override_warning_count"
        case systemEnvTakesPriority = "system_env_takes_priority"
    }
}

struct ZshConflictSummary: Codable, Sendable, Equatable {
    let manager: String
    let fileRole: ZshStartupFileRole
    let lineNumber: Int

    enum CodingKeys: String, CodingKey {
        case manager
        case fileRole = "file_role"
        case lineNumber = "line_number"
    }
}

struct ZshStatusSummary: Codable, Sendable, Equatable {
    let initOrderStatus: ShellInitOrderStatus
    let hasManagedFence: Bool
    let conflictCount: Int
    let conflicts: [ZshConflictSummary]
    let diagnosticSummary: String

    enum CodingKeys: String, CodingKey {
        case initOrderStatus = "init_order_status"
        case hasManagedFence = "has_managed_fence"
        case conflictCount = "conflict_count"
        case conflicts
        case diagnosticSummary = "diagnostic_summary"
    }
}

struct CatalogStatusSummary: Codable, Sendable, Equatable {
    let catalogDatabaseReady: Bool
    let stateDatabaseReady: Bool
    let formulaCount: Int
    let caskCount: Int
    let installedCount: Int
    let outdatedCount: Int
    let vfoxPluginCount: Int
    let launchAliasCount: Int

    enum CodingKeys: String, CodingKey {
        case catalogDatabaseReady = "catalog_database_ready"
        case stateDatabaseReady = "state_database_ready"
        case formulaCount = "formula_count"
        case caskCount = "cask_count"
        case installedCount = "installed_count"
        case outdatedCount = "outdated_count"
        case vfoxPluginCount = "vfox_plugin_count"
        case launchAliasCount = "launch_alias_count"
    }
}

struct SyncStateSummary: Codable, Sendable, Equatable {
    let source: SyncSource
    let lastOKAt: Date?
    let lastError: String?
    let recordCount: Int
    let schemaFallbackUsed: Bool
    let isStale: Bool

    enum CodingKeys: String, CodingKey {
        case source
        case lastOKAt = "last_ok_at"
        case lastError = "last_error"
        case recordCount = "record_count"
        case schemaFallbackUsed = "schema_fallback_used"
        case isStale = "is_stale"
    }
}

struct DoctorStatusSummary: Codable, Sendable, Equatable {
    let ok: Bool
    let findingCount: Int
    let findings: [String]
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case ok
        case findingCount = "finding_count"
        case findings
        case updatedAt = "updated_at"
    }
}

struct VulnsStatusSummary: Codable, Sendable, Equatable {
    let ok: Bool
    let checked: Int
    let complete: Bool
    let highSeverityFixableCount: Int
    let affectedFormulae: [String]
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case ok
        case checked
        case complete
        case highSeverityFixableCount = "high_severity_fixable_count"
        case affectedFormulae = "affected_formulae"
        case updatedAt = "updated_at"
    }
}

struct DiagnosticsStatusSummary: Codable, Sendable, Equatable {
    let brewDoctor: DoctorStatusSummary?
    let vfoxDoctor: DoctorStatusSummary?
    let brewVulns: VulnsStatusSummary?

    enum CodingKeys: String, CodingKey {
        case brewDoctor = "brew_doctor"
        case vfoxDoctor = "vfox_doctor"
        case brewVulns = "brew_vulns"
    }
}

struct StatusPayload: Codable, Sendable, Equatable {
    let version: String
    let homebrew: HomebrewStatusSummary
    let vfox: VfoxStatusSummary
    let xcodeCLT: XcodeCLTStatusSummary
    let proxy: ProxyStatusSummary
    let zsh: ZshStatusSummary
    let catalog: CatalogStatusSummary
    let syncStates: [SyncStateSummary]
    let diagnostics: DiagnosticsStatusSummary

    enum CodingKeys: String, CodingKey {
        case version
        case homebrew
        case vfox
        case xcodeCLT = "xcode_clt"
        case proxy
        case zsh
        case catalog
        case syncStates = "sync_states"
        case diagnostics
    }
}

struct QueryOwnershipSummary: Codable, Sendable, Equatable {
    let owner: EngineKind
    let vfoxPlugin: String?
    let reason: RuntimeOwnershipReason
    let redirectGuidance: String?

    enum CodingKeys: String, CodingKey {
        case owner
        case vfoxPlugin = "vfox_plugin"
        case reason
        case redirectGuidance = "redirect_guidance"
    }
}

struct SearchItemPayload: Codable, Sendable, Equatable {
    let kind: String
    let token: String
    let displayName: String
    let desc: String
    let version: String
    let tap: String?
    let installed: Bool
    let installedVersion: String?
    let outdated: Bool
    let hasPkgArtifact: Bool
    let owner: EngineKind
    let vfoxPlugin: String?
    let guardrailReason: RuntimeOwnershipReason
    let redirectGuidance: String?

    enum CodingKeys: String, CodingKey {
        case kind
        case token
        case displayName = "display_name"
        case desc
        case version
        case tap
        case installed
        case installedVersion = "installed_version"
        case outdated
        case hasPkgArtifact = "has_pkg_artifact"
        case owner
        case vfoxPlugin = "vfox_plugin"
        case guardrailReason = "guardrail_reason"
        case redirectGuidance = "redirect_guidance"
    }
}

struct SearchPayload: Codable, Sendable, Equatable {
    let query: String
    let queryClassification: QueryOwnershipSummary
    let totalMatched: Int
    let items: [SearchItemPayload]

    enum CodingKeys: String, CodingKey {
        case query
        case queryClassification = "query_classification"
        case totalMatched = "total_matched"
        case items
    }
}

enum InventoryScope: String, Codable, Sendable, Equatable {
    case all
    case brew
    case vfox
    case aliases
    case services
    case taps
}

struct InventoryItemPayload: Codable, Sendable, Equatable {
    let engine: String
    let kind: String
    let name: String
    let version: String?
    let installedVersions: [String]?
    let installedVersionsTruncated: Bool?
    let installedVersionsTotalCount: Int?
    let outdated: Bool?
    let tap: String?
    let scope: String?
    let targetPath: String?
    let caskToken: String?
    let enabled: Bool?

    init(
        engine: String,
        kind: String,
        name: String,
        version: String?,
        installedVersions: [String]?,
        installedVersionsTruncated: Bool? = nil,
        installedVersionsTotalCount: Int? = nil,
        outdated: Bool?,
        tap: String?,
        scope: String?,
        targetPath: String?,
        caskToken: String?,
        enabled: Bool?
    ) {
        self.engine = engine
        self.kind = kind
        self.name = name
        self.version = version
        self.installedVersions = installedVersions
        self.installedVersionsTruncated = installedVersionsTruncated
        self.installedVersionsTotalCount = installedVersionsTotalCount
        self.outdated = outdated
        self.tap = tap
        self.scope = scope
        self.targetPath = targetPath
        self.caskToken = caskToken
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case engine
        case kind
        case name
        case version
        case installedVersions = "installed_versions"
        case installedVersionsTruncated = "installed_versions_truncated"
        case installedVersionsTotalCount = "installed_versions_total_count"
        case outdated
        case tap
        case scope
        case targetPath = "target_path"
        case caskToken = "cask_token"
        case enabled
    }
}

struct InventoryPayload: Codable, Sendable, Equatable {
    let scope: InventoryScope
    let filter: String?
    let offset: Int
    let limit: Int
    let totalCount: Int
    let hasMore: Bool
    let items: [InventoryItemPayload]

    enum CodingKeys: String, CodingKey {
        case scope
        case filter
        case offset
        case limit
        case totalCount = "total_count"
        case hasMore = "has_more"
        case items
    }
}

struct GuardrailRedirectSummary: Codable, Sendable, Equatable {
    let requestedTarget: String
    let owner: EngineKind
    let vfoxPlugin: String
    let reason: RuntimeOwnershipReason
    let guidance: String

    enum CodingKeys: String, CodingKey {
        case requestedTarget = "requested_target"
        case owner
        case vfoxPlugin = "vfox_plugin"
        case reason
        case guidance
    }
}

struct PlanPayload: Codable, Sendable, Equatable {
    let planID: String
    let deepLink: String
    let createdAt: Date
    let expiresAt: Date
    let source: PlanSource
    let operations: [PlanOperation]
    let suggestedCLICommands: [String]
    let guardrailRedirects: [GuardrailRedirectSummary]

    enum CodingKeys: String, CodingKey {
        case planID = "plan_id"
        case deepLink = "deep_link"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case source
        case operations
        case suggestedCLICommands = "suggested_cli_commands"
        case guardrailRedirects = "guardrail_redirects"
    }
}

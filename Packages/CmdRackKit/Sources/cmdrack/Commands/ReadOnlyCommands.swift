import ArgumentParser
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

// MARK: - Shared Read-Only Operations (Used by CLI & MCP)

enum ReadOnlyOperations {
    static let maxUntrustedDescLength = 200
    static let maxDoctorFindingCount = 8
    static let maxVulnsAffectedCount = 12
    static let maxZshConflictCount = 8
    static let maxInstalledVersionsPerSDK = 20

    // MARK: 1. Inspect Environment (`status` / `rack_inspect_env`)

    static func inspectEnvironment(
        context: ReadOnlyRuntimeContext,
        includeVulns: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> (payload: StatusPayload, envelope: EncodedEnvelopeResult) {
        async let cltProbe = context.probeService.probeXcodeCLT()
        async let brewProbe = context.probeService.probeHomebrew()
        async let vfoxProbe = context.probeService.probeVfox()
        async let proxySnapshotOpt = try? context.proxySyncService.readNativeSnapshot()

        let (clt, brew, vfox, proxySnapshot) = await (cltProbe, brewProbe, vfoxProbe, proxySnapshotOpt)

        let formulaCount = (try? context.catalogStore.catalogCount(kind: .formula)) ?? 0
        let caskCount = (try? context.catalogStore.catalogCount(kind: .cask)) ?? 0
        let installedRecords = (try? context.catalogStore.listInstalledInventory()) ?? []
        let outdatedCount = installedRecords.filter(\.outdated).count
        let vfoxPlugins = (try? context.catalogStore.listVfoxPlugins()) ?? []
        let launchAliases = (try? context.stateStore.listLaunchAliases()) ?? []
        let syncRecords = (try? context.catalogStore.listSyncStates()) ?? []
        let cooldownSeconds =
            (try? context.stateStore.brewCatalogCooldownSeconds())
            ?? StateStore.defaultBrewCatalogCooldownSeconds

        let catalogReady =
            context.databaseManager.isCatalogReady
            && (formulaCount > 0 || caskCount > 0 || !vfoxPlugins.isEmpty || !installedRecords.isEmpty)

        let syncSummaries = syncRecords.map { record -> SyncStateSummary in
            let isRecordStale: Bool
            if let lastOK = record.lastOKAt {
                isRecordStale = now.timeIntervalSince(lastOK) > TimeInterval(cooldownSeconds)
            } else {
                isRecordStale = true
            }
            let sanitizedError = record.lastError.map {
                CLIOutputWriter.sanitizeAndRedact($0, maxLength: 160)
            }
            return SyncStateSummary(
                source: record.source,
                lastOKAt: record.lastOKAt,
                lastError: sanitizedError,
                recordCount: record.recordCount,
                schemaFallbackUsed: record.schemaFallbackUsed,
                isStale: isRecordStale
            )
        }

        let stale =
            !catalogReady
            || syncSummaries.contains { $0.isStale || $0.lastError != nil || $0.schemaFallbackUsed }
        let degraded = !catalogReady || !brew.isReady || !vfox.isInstalled

        let proxySummary: ProxyStatusSummary
        if let snapshot = proxySnapshot {
            proxySummary = ProxyStatusSummary(
                mode: snapshot.mode,
                brewEnvConfigured: snapshot.brewEnvConfig.mode == .manual,
                vfoxProxyEnabled: snapshot.vfoxProxyEnabled,
                systemOverrideWarningCount: snapshot.systemOverrideWarnings.count,
                systemEnvTakesPriority: snapshot.systemEnvTakesPriority
            )
        } else {
            let storedMode = (try? context.stateStore.proxyMode()) ?? .disabled
            proxySummary = ProxyStatusSummary(
                mode: storedMode,
                brewEnvConfigured: false,
                vfoxProxyEnabled: false,
                systemOverrideWarningCount: 0,
                systemEnvTakesPriority: false
            )
        }

        let zshScan = try? context.shellConfigStore.scanStartupChain()
        let zshSummary: ZshStatusSummary
        if let zshScan {
            let compactConflicts = Array(zshScan.conflicts.prefix(maxZshConflictCount)).map {
                ZshConflictSummary(
                    manager: $0.manager,
                    fileRole: $0.fileRole,
                    lineNumber: $0.lineNumber
                )
            }
            zshSummary = ZshStatusSummary(
                initOrderStatus: zshScan.initOrderStatus,
                hasManagedFence: zshScan.hasManagedFence,
                conflictCount: zshScan.conflicts.count,
                conflicts: compactConflicts,
                diagnosticSummary: CLIOutputWriter.sanitizeAndRedact(
                    zshScan.diagnosticSummary,
                    maxLength: maxUntrustedDescLength
                )
            )
        } else {
            zshSummary = ZshStatusSummary(
                initOrderStatus: .bothMissing,
                hasManagedFence: false,
                conflictCount: 0,
                conflicts: [],
                diagnosticSummary: "Zsh startup chain scan unavailable."
            )
        }

        let diagnostics = buildDiagnosticsSummary(
            catalogStore: context.catalogStore,
            includeVulns: includeVulns
        )

        let payload = StatusPayload(
            version: RackCoreInfo.version,
            homebrew: HomebrewStatusSummary(
                status: brew.status,
                version: brew.version,
                prefixWritable: brew.isPrefixWritable
            ),
            vfox: VfoxStatusSummary(
                installed: vfox.isInstalled,
                version: vfox.version
            ),
            xcodeCLT: XcodeCLTStatusSummary(
                installed: clt.isInstalled,
                developerDirectory: clt.developerDirectory
            ),
            proxy: proxySummary,
            zsh: zshSummary,
            catalog: CatalogStatusSummary(
                catalogDatabaseReady: context.databaseManager.isCatalogReady,
                stateDatabaseReady: context.databaseManager.isStateReady,
                formulaCount: formulaCount,
                caskCount: caskCount,
                installedCount: installedRecords.count,
                outdatedCount: outdatedCount,
                vfoxPluginCount: vfoxPlugins.count,
                launchAliasCount: launchAliases.count
            ),
            syncStates: syncSummaries,
            diagnostics: diagnostics
        )

        let (encoded, truncated) = try encodeStatusWithinBudget(
            payload: payload,
            correlationID: context.correlationID,
            stale: stale,
            catalogReady: catalogReady,
            degraded: degraded
        )

        let summary =
            "status brew=\(brew.status.rawValue) vfox=\(vfox.isInstalled) catalog_ready=\(catalogReady) degraded=\(degraded)"
        return (
            payload,
            EncodedEnvelopeResult(
                data: encoded,
                ok: true,
                catalogReady: catalogReady,
                degraded: degraded,
                stale: stale,
                truncated: truncated,
                summary: summary,
                errorCode: nil
            )
        )
    }

    // MARK: 2. Search & Classify (`search` / `rack_search_and_classify`)

    static func searchAndClassify(
        context: ReadOnlyRuntimeContext,
        rawQuery: String,
        limit: Int,
        maxAllowedLimit: Int
    ) async throws -> (payload: SearchPayload, envelope: EncodedEnvelopeResult) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Search query must not be empty.",
                recovery: "Provide a non-empty package or runtime search query."
            )
        }
        guard limit > 0 else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Search limit must be greater than zero.",
                recovery: "Pass a positive integer for limit (1...\(maxAllowedLimit))."
            )
        }
        let effectiveLimit = min(limit, maxAllowedLimit)

        let brewCatalogCount = (try? context.catalogStore.catalogCount()) ?? 0
        let allVfoxPlugins = (try? context.catalogStore.listVfoxPlugins()) ?? []
        let availablePluginNames = Set(allVfoxPlugins.map { $0.name.lowercased() })
        let catalogReady = context.databaseManager.isCatalogReady && (brewCatalogCount > 0 || !allVfoxPlugins.isEmpty)

        let queryClassification = buildQueryOwnershipSummary(
            token: query,
            availablePlugins: availablePluginNames
        )

        var items: [SearchItemPayload] = []
        var totalMatched = 0
        var degraded = !catalogReady
        var stale = !catalogReady
        let probeLimit = max(effectiveLimit + 1, maxAllowedLimit + 1)

        if catalogReady {
            let syncStates = (try? context.catalogStore.listSyncStates()) ?? []
            let cooldownSeconds =
                (try? context.stateStore.brewCatalogCooldownSeconds())
                ?? StateStore.defaultBrewCatalogCooldownSeconds
            let now = Date()
            stale = syncStates.contains { record in
                if record.lastError != nil || record.schemaFallbackUsed {
                    return true
                }
                if let lastOK = record.lastOKAt {
                    return now.timeIntervalSince(lastOK) > TimeInterval(cooldownSeconds)
                }
                return true
            }

            let brewMatches = try context.catalogStore.search(query: query, limit: probeLimit)
            let vfoxMatches = try context.catalogStore.listVfoxPlugins(query: query)
            var seenVfoxNames: Set<String> = []
            let uniqueVfoxMatches = vfoxMatches.filter {
                seenVfoxNames.insert($0.name.lowercased()).inserted
            }
            totalMatched = brewMatches.count + uniqueVfoxMatches.count

            for match in brewMatches.prefix(effectiveLimit) {
                let record = match.record
                let cleanDesc = CLIOutputWriter.sanitizeAndRedact(
                    record.desc,
                    maxLength: maxUntrustedDescLength
                )
                let cleanName = CLIOutputWriter.sanitizeAndRedact(
                    record.displayName,
                    maxLength: 100
                )

                let classification: OwnershipClassification
                if record.kind == .formula {
                    classification = RuntimeGuardrail.classify(
                        formulaToken: record.token,
                        availablePlugins: availablePluginNames,
                        isDirectUserRequest: true
                    )
                } else {
                    classification = OwnershipClassification(
                        formulaToken: record.token,
                        normalizedBaseToken: record.token.lowercased(),
                        owner: .brew,
                        reason: .notLanguageRuntime
                    )
                }

                let guidance = makeRedirectGuidance(for: classification)
                items.append(
                    SearchItemPayload(
                        kind: record.kind.rawValue,
                        token: record.token,
                        displayName: cleanName,
                        desc: cleanDesc,
                        version: record.version,
                        tap: record.tap,
                        installed: match.isInstalled,
                        installedVersion: match.installedVersion,
                        outdated: match.outdated,
                        hasPkgArtifact: record.hasPkgArtifact,
                        owner: classification.owner,
                        vfoxPlugin: classification.vfoxPlugin,
                        guardrailReason: classification.reason,
                        redirectGuidance: guidance
                    )
                )
            }

            let existingTokens = Set(items.map { "\($0.kind):\($0.token.lowercased())" })
            for plugin in uniqueVfoxMatches where items.count < effectiveLimit {
                let key = "vfox_plugin:\(plugin.name.lowercased())"
                guard !existingTokens.contains(key) else { continue }
                let cleanDesc = CLIOutputWriter.sanitizeAndRedact(
                    plugin.description,
                    maxLength: maxUntrustedDescLength
                )
                items.append(
                    SearchItemPayload(
                        kind: "vfox_plugin",
                        token: plugin.name,
                        displayName: plugin.name,
                        desc: cleanDesc,
                        version: "",
                        tap: nil,
                        installed: context.vfoxService.installedPluginDirectory(for: plugin.name) != nil,
                        installedVersion: nil,
                        outdated: false,
                        hasPkgArtifact: false,
                        owner: .vfox,
                        vfoxPlugin: plugin.name,
                        guardrailReason: .managedLanguageRuntime,
                        redirectGuidance: "Manage '\(plugin.name)' runtime versions via vfox."
                    )
                )
            }
        } else {
            degraded = true
            stale = true
            let fallbackItems = await fallbackBrewSearch(
                context: context,
                query: query,
                limit: probeLimit
            )
            totalMatched = fallbackItems.count
            items.append(contentsOf: fallbackItems.prefix(effectiveLimit))
        }

        let clampedItems = Array(items.prefix(effectiveLimit))
        let initiallyTruncated = totalMatched > clampedItems.count
        let echoedQuery = CLIOutputWriter.sanitizeAndRedact(query, maxLength: 120)

        let encoded = try ResponseBudgetEnforcer.encodeListWithinBudget(
            items: clampedItems,
            maxBytes: ResponseBudgetEnforcer.maxResponseBytes,
            correlationID: context.correlationID,
            stale: stale,
            catalogReady: catalogReady,
            degraded: degraded,
            initiallyTruncated: initiallyTruncated
        ) { budgetedItems in
            SearchPayload(
                query: echoedQuery,
                queryClassification: queryClassification,
                totalMatched: totalMatched,
                items: budgetedItems
            )
        }

        let decodedEnvelope = try? ActionPlan.makeJSONDecoder().decode(
            CLIResponseEnvelope<SearchPayload>.self,
            from: encoded
        )
        let finalPayload =
            decodedEnvelope?.data
            ?? SearchPayload(
                query: echoedQuery,
                queryClassification: queryClassification,
                totalMatched: totalMatched,
                items: clampedItems
            )
        let wasTruncated = decodedEnvelope?.truncated ?? initiallyTruncated

        let summary =
            "search query='\(CLIOutputWriter.sanitizeAndRedact(query, maxLength: 40))' matched=\(totalMatched) returned=\(finalPayload.items.count) degraded=\(degraded)"
        return (
            finalPayload,
            EncodedEnvelopeResult(
                data: encoded,
                ok: true,
                catalogReady: catalogReady,
                degraded: degraded,
                stale: stale,
                truncated: wasTruncated,
                summary: summary,
                errorCode: nil
            )
        )
    }

    // MARK: 3. Inventory (`rack_inventory`)

    static func inventory(
        context: ReadOnlyRuntimeContext,
        scopeRaw: String?,
        filterRaw: String?,
        limit: Int,
        offset: Int
    ) async throws -> (payload: InventoryPayload, envelope: EncodedEnvelopeResult) {
        let scope: InventoryScope
        if let scopeRaw, !scopeRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = scopeRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let parsed = InventoryScope(rawValue: normalized) else {
                throw CLIValidationFailure(
                    code: "invalid_arguments",
                    message: "Unsupported inventory scope '\(scopeRaw)'.",
                    recovery: "Use one of: all, brew, vfox, aliases."
                )
            }
            scope = parsed
        } else {
            scope = .all
        }

        guard limit > 0 else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Inventory limit must be greater than zero.",
                recovery: "Pass a positive integer between 1 and 50."
            )
        }
        guard offset >= 0 else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Inventory offset must be zero or greater.",
                recovery: "Pass a non-negative integer offset."
            )
        }

        let effectiveLimit = min(limit, 50)
        let filterText = filterRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredFilter = (filterText?.isEmpty == false) ? filterText?.lowercased() : nil

        let installedBrew = (try? context.catalogStore.listInstalledInventory()) ?? []
        let aliases = (try? context.stateStore.listLaunchAliases()) ?? []
        let catalogReady = context.databaseManager.isCatalogReady
        let stateReady = context.databaseManager.isStateReady

        struct InventoryCandidate {
            let item: InventoryItemPayload
            let fullTargetPath: String?
        }

        var combined: [InventoryCandidate] = []

        if scope == .all || scope == .brew {
            for record in installedBrew {
                combined.append(
                    InventoryCandidate(
                        item: InventoryItemPayload(
                            engine: "brew",
                            kind: record.kind.rawValue,
                            name: record.token,
                            version: record.installedVersion,
                            installedVersions: nil,
                            outdated: record.outdated,
                            tap: record.tap,
                            scope: nil,
                            targetPath: nil,
                            caskToken: nil,
                            enabled: nil
                        ),
                        fullTargetPath: nil
                    )
                )
            }
        }

        if scope == .all || scope == .vfox {
            let sdks = (try? await context.vfoxService.localSDKMatrix()) ?? []
            for sdk in sdks {
                let sanitizedVersions = sdk.installedVersions.map {
                    CLIOutputWriter.sanitizeAndRedact($0, maxLength: 40)
                }
                let versionsTruncated = sanitizedVersions.count > maxInstalledVersionsPerSDK
                let cappedVersions =
                    versionsTruncated
                    ? Array(sanitizedVersions.prefix(maxInstalledVersionsPerSDK))
                    : sanitizedVersions

                combined.append(
                    InventoryCandidate(
                        item: InventoryItemPayload(
                            engine: "vfox",
                            kind: "sdk",
                            name: sdk.plugin,
                            version: sdk.activeVersion,
                            installedVersions: cappedVersions,
                            installedVersionsTruncated: versionsTruncated ? true : nil,
                            installedVersionsTotalCount: versionsTruncated ? sanitizedVersions.count : nil,
                            outdated: nil,
                            tap: nil,
                            scope: sdk.activeScope,
                            targetPath: nil,
                            caskToken: nil,
                            enabled: nil
                        ),
                        fullTargetPath: nil
                    )
                )
            }
        }

        if scope == .all || scope == .aliases {
            for alias in aliases {
                combined.append(
                    InventoryCandidate(
                        item: InventoryItemPayload(
                            engine: "alias",
                            kind: alias.origin.rawValue,
                            name: alias.alias,
                            version: nil,
                            installedVersions: nil,
                            outdated: nil,
                            tap: nil,
                            scope: nil,
                            targetPath: CLIOutputWriter.sanitizeAndRedact(
                                alias.targetPath,
                                maxLength: maxUntrustedDescLength
                            ),
                            caskToken: alias.caskToken,
                            enabled: alias.enabled
                        ),
                        fullTargetPath: alias.targetPath
                    )
                )
            }
        }

        let filtered: [InventoryItemPayload]
        if let loweredFilter {
            filtered = combined.compactMap { candidate in
                let item = candidate.item
                if item.name.lowercased().contains(loweredFilter) {
                    return item
                }
                if let caskToken = item.caskToken, caskToken.lowercased().contains(loweredFilter) {
                    return item
                }
                if let targetPath = candidate.fullTargetPath ?? item.targetPath,
                    targetPath.lowercased().contains(loweredFilter)
                {
                    return item
                }
                if let tap = item.tap, tap.lowercased().contains(loweredFilter) {
                    return item
                }
                return nil
            }
        } else {
            filtered = combined.map(\.item)
        }

        let totalCount = filtered.count
        let pageItems: [InventoryItemPayload]
        if offset < totalCount {
            let end = min(offset + effectiveLimit, totalCount)
            pageItems = Array(filtered[offset..<end])
        } else {
            pageItems = []
        }
        let hasMore = (offset + pageItems.count) < totalCount
        let pageHasCappedVersions = pageItems.contains { $0.installedVersionsTruncated == true }

        let degraded: Bool
        switch scope {
        case .all:
            degraded = !catalogReady || !stateReady
        case .brew:
            degraded = !catalogReady
        case .vfox:
            degraded = false
        case .aliases:
            degraded = !stateReady
        }

        let cleanFilter = filterText.flatMap { raw -> String? in
            guard !raw.isEmpty else { return nil }
            let sanitized = CLIOutputWriter.sanitizeAndRedact(raw, maxLength: 80)
            return CLIOutputWriter.truncateToUTF8ByteLimit(sanitized, maxBytes: 240).text
        }

        var encoded = try ResponseBudgetEnforcer.encodeListWithinBudget(
            items: pageItems,
            maxBytes: ResponseBudgetEnforcer.maxResponseBytes,
            correlationID: context.correlationID,
            stale: !catalogReady,
            catalogReady: catalogReady,
            degraded: degraded,
            initiallyTruncated: hasMore || pageHasCappedVersions
        ) { budgetedItems in
            let pageHasMore = (offset + budgetedItems.count) < totalCount
            return InventoryPayload(
                scope: scope,
                filter: cleanFilter,
                offset: offset,
                limit: effectiveLimit,
                totalCount: totalCount,
                hasMore: pageHasMore,
                items: budgetedItems
            )
        }

        var decodedEnvelope = try? ActionPlan.makeJSONDecoder().decode(
            CLIResponseEnvelope<InventoryPayload>.self,
            from: encoded
        )

        // Pagination forward-progress guard: never emit `items: []` with `has_more: true`
        // when the requested page was non-empty (which would trap clients in an infinite offset loop).
        if !pageItems.isEmpty, (decodedEnvelope?.data?.items.isEmpty ?? true) {
            let compactedFirst = compactInventoryItem(pageItems[0])
            let compactPayload = InventoryPayload(
                scope: scope,
                filter: cleanFilter,
                offset: offset,
                limit: effectiveLimit,
                totalCount: totalCount,
                hasMore: (offset + 1) < totalCount,
                items: [compactedFirst]
            )
            let compactEnvelope = CLIResponseEnvelope(
                ok: true,
                correlationID: context.correlationID,
                stale: !catalogReady,
                catalogReady: catalogReady,
                degraded: degraded,
                truncated: true,
                data: compactPayload,
                error: nil
            )
            let compactData: Data
            do {
                compactData = try ActionPlan.makeJSONEncoder().encode(compactEnvelope)
            } catch {
                throw RackError.jsonDecodeFailed(source: "InventoryPayload", detail: error.localizedDescription)
            }
            guard compactData.count <= ResponseBudgetEnforcer.maxResponseBytes else {
                throw RackError.jsonDecodeFailed(
                    source: "InventoryPayload",
                    detail:
                        "Inventory item at offset \(offset) exceeds maximum response budget of \(ResponseBudgetEnforcer.maxResponseBytes) bytes."
                )
            }
            encoded = compactData
            decodedEnvelope = compactEnvelope
        }

        let finalPayload =
            decodedEnvelope?.data
            ?? InventoryPayload(
                scope: scope,
                filter: cleanFilter,
                offset: offset,
                limit: effectiveLimit,
                totalCount: totalCount,
                hasMore: hasMore,
                items: pageItems
            )
        let wasTruncated = decodedEnvelope?.truncated ?? (hasMore || pageHasCappedVersions)
        let summary =
            "inventory scope=\(scope.rawValue) total=\(totalCount) returned=\(finalPayload.items.count) degraded=\(degraded)"

        return (
            finalPayload,
            EncodedEnvelopeResult(
                data: encoded,
                ok: true,
                catalogReady: catalogReady,
                degraded: degraded,
                stale: !catalogReady,
                truncated: wasTruncated,
                summary: summary,
                errorCode: nil
            )
        )
    }

    // MARK: 4. Action Planning (`plan` / `rack_plan_action`)

    static func createActionPlan(
        context: ReadOnlyRuntimeContext,
        actionRaw: String,
        targets: [String],
        version: String?,
        projectPath: String?,
        source: PlanSource,
        now: Date = Date()
    ) throws -> (payload: PlanPayload, envelope: EncodedEnvelopeResult) {
        let action = try parseActionKind(actionRaw)
        guard !targets.isEmpty else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "At least one target package or SDK name is required.",
                recovery: "Pass one or more valid targets (e.g. --target jq or --target node@22)."
            )
        }

        for rawTarget in targets {
            guard PlanOperation.isValidTarget(rawTarget) else {
                let sanitized = CredentialRedactor.sanitizeUntrustedText(rawTarget, maxLength: 60)
                throw CLIValidationFailure(
                    code: "invalid_target",
                    message: "Invalid target identifier '\(sanitized)'.",
                    recovery:
                        "Targets must match ^[A-Za-z0-9._@/+:-]+$, must not start with '-', and must not contain '..'."
                )
            }
        }

        let normalizedVersion: String?
        if let rawVersion = version {
            let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedVersion = nil
            } else {
                guard PlanOperation.isValidTarget(trimmed) else {
                    throw CLIValidationFailure(
                        code: "invalid_arguments",
                        message: "Invalid version string.",
                        recovery: "Provide a clean version identifier such as 22.14.0 or 3.13."
                    )
                }
                normalizedVersion = trimmed
            }
        } else {
            normalizedVersion = nil
        }

        let normalizedProjectPath: String?
        if let rawProject = projectPath {
            let trimmed = rawProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedProjectPath = nil
            } else {
                guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
                    throw CLIValidationFailure(
                        code: "invalid_arguments",
                        message: "Project path contains forbidden control characters.",
                        recovery: "Pass a valid local filesystem directory path."
                    )
                }
                normalizedProjectPath = trimmed
            }
        } else {
            normalizedProjectPath = nil
        }

        var operations: [PlanOperation] = []
        var suggestedCommands: [String] = []
        var redirects: [GuardrailRedirectSummary] = []

        for rawTarget in targets {
            let classification = try context.runtimeGuardrail.classify(
                formulaToken: rawTarget,
                isDirectUserRequest: true
            )

            if action == .switchSDK {
                let pluginName = classification.vfoxPlugin ?? rawTarget
                let effectiveVersion = normalizedVersion ?? classification.suggestedVersion
                let operation = PlanOperation(
                    engine: .vfox,
                    action: .switchSDK,
                    target: pluginName,
                    version: effectiveVersion,
                    projectPath: normalizedProjectPath
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: false)
                )
                continue
            }

            if classification.shouldRedirectToVfox, let pluginName = classification.vfoxPlugin {
                let effectiveVersion = normalizedVersion ?? classification.suggestedVersion
                if action == .uninstall {
                    guard let concreteVersion = effectiveVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                        !concreteVersion.isEmpty,
                        concreteVersion.lowercased() != "latest"
                    else {
                        throw CLIValidationFailure(
                            code: "invalid_arguments",
                            message:
                                "vfox uninstall requires an explicit concrete version (cannot be omitted or 'latest').",
                            recovery: "Pass --version <x.y.z> or <plugin>@<x.y.z> for an installed SDK version."
                        )
                    }
                }
                let operation = PlanOperation(
                    engine: .vfox,
                    action: action,
                    target: pluginName,
                    version: effectiveVersion,
                    projectPath: normalizedProjectPath
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: false)
                )
                redirects.append(
                    GuardrailRedirectSummary(
                        requestedTarget: rawTarget,
                        owner: .vfox,
                        vfoxPlugin: pluginName,
                        reason: classification.reason,
                        guidance: "Routed language runtime '\(rawTarget)' to vfox plugin '\(pluginName)'."
                    )
                )
            } else {
                let resolvedPackageKind = resolveBrewPackageKind(
                    for: rawTarget,
                    action: action,
                    catalogStore: context.catalogStore
                )
                let operation = PlanOperation(
                    engine: .brew,
                    action: action,
                    target: rawTarget,
                    version: normalizedVersion,
                    projectPath: nil,
                    packageKind: resolvedPackageKind
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: resolvedPackageKind == .cask)
                )
            }
        }

        let plan = ActionPlan(
            createdAt: now,
            source: source,
            operations: operations
        )
        try context.planStore.save(plan, now: now)

        let catalogReady = context.databaseManager.isCatalogReady
        let payload = PlanPayload(
            planID: plan.planID.uuidString.lowercased(),
            deepLink: plan.deepLinkString,
            createdAt: plan.createdAt,
            expiresAt: plan.expiresAt,
            source: plan.source,
            operations: plan.operations,
            suggestedCLICommands: suggestedCommands,
            guardrailRedirects: redirects
        )

        let (encoded, truncated) = try encodePlanWithinBudget(
            payload: payload,
            correlationID: context.correlationID,
            catalogReady: catalogReady
        )

        let summary =
            "plan action=\(action.rawValue) ops=\(operations.count) redirects=\(redirects.count) plan_id=\(payload.planID)"
        return (
            payload,
            EncodedEnvelopeResult(
                data: encoded,
                ok: true,
                catalogReady: catalogReady,
                degraded: !catalogReady,
                stale: !catalogReady,
                truncated: truncated,
                summary: summary,
                errorCode: nil
            )
        )
    }

    // MARK: - Private Helpers

    private static func resolveBrewPackageKind(
        for token: String,
        action: PlanActionKind,
        catalogStore: CatalogStore
    ) -> PackageKind? {
        let installedCask = (try? catalogStore.installedRecord(kind: .cask, token: token)) != nil
        let installedFormula = (try? catalogStore.installedRecord(kind: .formula, token: token)) != nil
        if action == .upgrade || action == .uninstall {
            if installedCask && !installedFormula {
                return .cask
            }
            if installedFormula && !installedCask {
                return .formula
            }
            if installedCask && installedFormula {
                return nil
            }
        }

        let catalogCask = installedCask || ((try? catalogStore.catalogRecord(kind: .cask, token: token)) != nil)
        let catalogFormula =
            installedFormula || ((try? catalogStore.catalogRecord(kind: .formula, token: token)) != nil)
        if catalogCask && !catalogFormula {
            return .cask
        }
        if catalogFormula && !catalogCask {
            return .formula
        }
        return nil
    }

    static func parseActionKind(_ raw: String) throws(CLIValidationFailure) -> PlanActionKind {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "install":
            return .install
        case "upgrade":
            return .upgrade
        case "uninstall":
            return .uninstall
        case "switch-sdk", "switch_sdk":
            return .switchSDK
        default:
            let sanitized = CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 40)
            throw CLIValidationFailure(
                code: "invalid_action",
                message: "Unsupported plan action '\(sanitized)'.",
                recovery: "Use one of: install, upgrade, uninstall, switch-sdk."
            )
        }
    }

    private static func buildQueryOwnershipSummary(
        token: String,
        availablePlugins: Set<String>
    ) -> QueryOwnershipSummary {
        let classification = RuntimeGuardrail.classify(
            formulaToken: token,
            availablePlugins: availablePlugins,
            isDirectUserRequest: true
        )
        return QueryOwnershipSummary(
            owner: classification.owner,
            vfoxPlugin: classification.vfoxPlugin,
            reason: classification.reason,
            redirectGuidance: makeRedirectGuidance(for: classification)
        )
    }

    private static func makeRedirectGuidance(for classification: OwnershipClassification) -> String? {
        guard classification.shouldRedirectToVfox, let plugin = classification.vfoxPlugin else {
            return nil
        }
        return "Language runtime owned by vfox: manage with plugin '\(plugin)' instead of Homebrew."
    }

    private static func buildDiagnosticsSummary(
        catalogStore: CatalogStore,
        includeVulns: Bool
    ) -> DiagnosticsStatusSummary {
        let decoder = ActionPlan.makeJSONDecoder()

        let brewDoctor: DoctorStatusSummary?
        if let snapshot = try? catalogStore.diagnosticSnapshot(for: .brewDoctor) {
            if let report = try? decoder.decode(BrewDoctorReport.self, from: Data(snapshot.payloadJSON.utf8)) {
                let findings = Array(report.findings.prefix(maxDoctorFindingCount)).map {
                    CLIOutputWriter.sanitizeAndRedact($0.text, maxLength: maxUntrustedDescLength)
                }
                brewDoctor = DoctorStatusSummary(
                    ok: report.ok,
                    findingCount: report.findings.count,
                    findings: findings,
                    updatedAt: report.updatedAt
                )
            } else {
                brewDoctor = DoctorStatusSummary(
                    ok: snapshot.ok,
                    findingCount: snapshot.ok ? 0 : 1,
                    findings: [],
                    updatedAt: snapshot.updatedAt
                )
            }
        } else {
            brewDoctor = nil
        }

        let vfoxDoctor: DoctorStatusSummary?
        if let snapshot = try? catalogStore.diagnosticSnapshot(for: .vfoxDoctor) {
            if let report = try? decoder.decode(VfoxDoctorReport.self, from: Data(snapshot.payloadJSON.utf8)) {
                let findings = Array(report.findings.prefix(maxDoctorFindingCount)).map {
                    CLIOutputWriter.sanitizeAndRedact(
                        "\($0.severity): \($0.message)", maxLength: maxUntrustedDescLength)
                }
                vfoxDoctor = DoctorStatusSummary(
                    ok: report.ok,
                    findingCount: report.findings.count,
                    findings: findings,
                    updatedAt: report.updatedAt
                )
            } else {
                vfoxDoctor = DoctorStatusSummary(
                    ok: snapshot.ok,
                    findingCount: snapshot.ok ? 0 : 1,
                    findings: [],
                    updatedAt: snapshot.updatedAt
                )
            }
        } else {
            vfoxDoctor = nil
        }

        let brewVulns: VulnsStatusSummary?
        if includeVulns, let snapshot = try? catalogStore.diagnosticSnapshot(for: .brewVulns) {
            if let report = try? decoder.decode(BrewVulnsReport.self, from: Data(snapshot.payloadJSON.utf8)) {
                let affected = Array(report.findings.map(\.formula).prefix(maxVulnsAffectedCount))
                brewVulns = VulnsStatusSummary(
                    ok: report.ok,
                    checked: report.checked,
                    complete: report.complete,
                    highSeverityFixableCount: report.highSeverityFixableCount,
                    affectedFormulae: affected,
                    updatedAt: report.updatedAt
                )
            } else {
                brewVulns = VulnsStatusSummary(
                    ok: snapshot.ok,
                    checked: 0,
                    complete: false,
                    highSeverityFixableCount: 0,
                    affectedFormulae: [],
                    updatedAt: snapshot.updatedAt
                )
            }
        } else {
            brewVulns = nil
        }

        return DiagnosticsStatusSummary(
            brewDoctor: brewDoctor,
            vfoxDoctor: vfoxDoctor,
            brewVulns: brewVulns
        )
    }

    private static func fallbackBrewSearch(
        context: ReadOnlyRuntimeContext,
        query: String,
        limit: Int
    ) async -> [SearchItemPayload] {
        let brewPath = context.paths.homebrewExecutableURL.path
        guard FileManager.default.isExecutableFile(atPath: brewPath) else {
            return []
        }
        guard PlanOperation.isValidTarget(query) else {
            return []
        }

        let spec = CommandSpec(
            executablePath: brewPath,
            arguments: ["search", "--", query],
            workingDirectory: context.paths.homeDirectoryURL.path,
            timeout: .seconds(5)
        )
        guard let output = try? await context.commandRunner.run(spec) else {
            return []
        }

        var items: [SearchItemPayload] = []
        var currentKind: PackageKind = .formula

        for rawLine in output.stdoutString.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }
            if trimmed.hasPrefix("==>") {
                if trimmed.lowercased().contains("cask") {
                    currentKind = .cask
                } else {
                    currentKind = .formula
                }
                continue
            }
            for rawToken in trimmed.split(whereSeparator: \.isWhitespace) {
                let token = String(rawToken)
                guard PlanOperation.isValidTarget(token) else { continue }
                let classification: OwnershipClassification
                if currentKind == .formula {
                    classification = RuntimeGuardrail.classify(
                        formulaToken: token,
                        availablePlugins: [],
                        isDirectUserRequest: true
                    )
                } else {
                    classification = OwnershipClassification(
                        formulaToken: token,
                        normalizedBaseToken: token.lowercased(),
                        owner: .brew,
                        reason: .notLanguageRuntime
                    )
                }
                items.append(
                    SearchItemPayload(
                        kind: currentKind.rawValue,
                        token: token,
                        displayName: token,
                        desc: "",
                        version: "",
                        tap: nil,
                        installed: false,
                        installedVersion: nil,
                        outdated: false,
                        hasPkgArtifact: false,
                        owner: classification.owner,
                        vfoxPlugin: classification.vfoxPlugin,
                        guardrailReason: classification.reason,
                        redirectGuidance: makeRedirectGuidance(for: classification)
                    )
                )
                if items.count >= limit {
                    return items
                }
            }
        }
        return items
    }

    private static func compactInventoryItem(_ item: InventoryItemPayload) -> InventoryItemPayload {
        let hadVersions = !(item.installedVersions?.isEmpty ?? true)
        let totalVersionCount = item.installedVersionsTotalCount ?? item.installedVersions?.count
        return InventoryItemPayload(
            engine: item.engine,
            kind: item.kind,
            name: CLIOutputWriter.truncateToUTF8ByteLimit(item.name, maxBytes: 120).text,
            version: item.version.map { CLIOutputWriter.truncateToUTF8ByteLimit($0, maxBytes: 40).text },
            installedVersions: nil,
            installedVersionsTruncated: hadVersions ? true : item.installedVersionsTruncated,
            installedVersionsTotalCount: hadVersions ? totalVersionCount : item.installedVersionsTotalCount,
            outdated: item.outdated,
            tap: item.tap.map { CLIOutputWriter.truncateToUTF8ByteLimit($0, maxBytes: 80).text },
            scope: item.scope.map { CLIOutputWriter.truncateToUTF8ByteLimit($0, maxBytes: 40).text },
            targetPath: item.targetPath.map { CLIOutputWriter.truncateToUTF8ByteLimit($0, maxBytes: 120).text },
            caskToken: item.caskToken.map { CLIOutputWriter.truncateToUTF8ByteLimit($0, maxBytes: 80).text },
            enabled: item.enabled
        )
    }

    private static func suggestedCLICommand(for operation: PlanOperation, isCask: Bool) -> String {
        switch operation.engine {
        case .brew:
            let caskFlag = isCask ? " --cask" : ""
            switch operation.action {
            case .install:
                return "brew install\(caskFlag) \(operation.target)"
            case .upgrade:
                return "brew upgrade\(caskFlag) \(operation.target)"
            case .uninstall:
                return "brew uninstall\(caskFlag) \(operation.target)"
            case .switchSDK:
                return "brew info \(operation.target)"
            }
        case .vfox:
            let sdkSpec = operation.version.map { "\(operation.target)@\($0)" } ?? operation.target
            switch operation.action {
            case .install:
                return "vfox add \(operation.target) && vfox install \(sdkSpec)"
            case .upgrade:
                return "vfox update \(operation.target) && vfox install \(sdkSpec)"
            case .uninstall:
                return "vfox uninstall \(sdkSpec)"
            case .switchSDK:
                if let projectPath = operation.projectPath {
                    let quotedPath = ShellConfigStore.posixSingleQuoted(projectPath)
                    return "cd \(quotedPath) && vfox use -p \(sdkSpec)"
                }
                return "vfox use -g \(sdkSpec)"
            }
        }
    }

    private static func encodeStatusWithinBudget(
        payload: StatusPayload,
        correlationID: UUID,
        stale: Bool,
        catalogReady: Bool,
        degraded: Bool
    ) throws(RackError) -> (Data, Bool) {
        let encoder = ActionPlan.makeJSONEncoder()
        let maxBytes = ResponseBudgetEnforcer.maxResponseBytes

        func encode(_ candidate: StatusPayload, truncated: Bool) throws(RackError) -> Data {
            let envelope = CLIResponseEnvelope(
                ok: true,
                correlationID: correlationID,
                stale: stale,
                catalogReady: catalogReady,
                degraded: degraded,
                truncated: truncated,
                data: candidate,
                error: nil
            )
            do {
                return try encoder.encode(envelope)
            } catch {
                throw .jsonDecodeFailed(source: "StatusPayload", detail: error.localizedDescription)
            }
        }

        let full = try encode(payload, truncated: false)
        if full.count <= maxBytes {
            return (full, false)
        }

        let compactDiagnostics = DiagnosticsStatusSummary(
            brewDoctor: payload.diagnostics.brewDoctor.map {
                DoctorStatusSummary(ok: $0.ok, findingCount: $0.findingCount, findings: [], updatedAt: $0.updatedAt)
            },
            vfoxDoctor: payload.diagnostics.vfoxDoctor.map {
                DoctorStatusSummary(ok: $0.ok, findingCount: $0.findingCount, findings: [], updatedAt: $0.updatedAt)
            },
            brewVulns: payload.diagnostics.brewVulns.map {
                VulnsStatusSummary(
                    ok: $0.ok,
                    checked: $0.checked,
                    complete: $0.complete,
                    highSeverityFixableCount: $0.highSeverityFixableCount,
                    affectedFormulae: [],
                    updatedAt: $0.updatedAt
                )
            }
        )
        let compactZsh = ZshStatusSummary(
            initOrderStatus: payload.zsh.initOrderStatus,
            hasManagedFence: payload.zsh.hasManagedFence,
            conflictCount: payload.zsh.conflictCount,
            conflicts: [],
            diagnosticSummary: CredentialRedactor.sanitizeUntrustedText(payload.zsh.diagnosticSummary, maxLength: 100)
        )
        let trimmedPayload = StatusPayload(
            version: payload.version,
            homebrew: payload.homebrew,
            vfox: payload.vfox,
            xcodeCLT: payload.xcodeCLT,
            proxy: payload.proxy,
            zsh: compactZsh,
            catalog: payload.catalog,
            syncStates: payload.syncStates,
            diagnostics: compactDiagnostics
        )
        let compact = try encode(trimmedPayload, truncated: true)
        if compact.count <= maxBytes {
            return (compact, true)
        }

        let minimalPayload = StatusPayload(
            version: payload.version,
            homebrew: payload.homebrew,
            vfox: payload.vfox,
            xcodeCLT: payload.xcodeCLT,
            proxy: payload.proxy,
            zsh: compactZsh,
            catalog: payload.catalog,
            syncStates: [],
            diagnostics: compactDiagnostics
        )
        let minimal = try encode(minimalPayload, truncated: true)
        if minimal.count <= maxBytes {
            return (minimal, true)
        }
        throw .jsonDecodeFailed(
            source: "StatusPayload",
            detail: "Serialized status envelope exceeds maximum budget of \(maxBytes) bytes."
        )
    }

    private static func encodePlanWithinBudget(
        payload: PlanPayload,
        correlationID: UUID,
        catalogReady: Bool
    ) throws(RackError) -> (Data, Bool) {
        let maxBytes = ResponseBudgetEnforcer.maxResponseBytes
        let encoded = try ResponseBudgetEnforcer.encodeListWithinBudget(
            items: payload.operations,
            maxBytes: maxBytes,
            correlationID: correlationID,
            stale: !catalogReady,
            catalogReady: catalogReady,
            degraded: !catalogReady,
            initiallyTruncated: false
        ) { budgetedOps in
            let isTrimmed = budgetedOps.count < payload.operations.count
            return PlanPayload(
                planID: payload.planID,
                deepLink: payload.deepLink,
                createdAt: payload.createdAt,
                expiresAt: payload.expiresAt,
                source: payload.source,
                operations: budgetedOps,
                suggestedCLICommands: Array(payload.suggestedCLICommands.prefix(budgetedOps.count)),
                guardrailRedirects: isTrimmed ? [] : payload.guardrailRedirects
            )
        }
        let decoded = try? ActionPlan.makeJSONDecoder().decode(CLIResponseEnvelope<PlanPayload>.self, from: encoded)
        return (encoded, decoded?.truncated ?? false)
    }
}

// MARK: - CLI Subcommands

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Inspect local Homebrew, vfox, proxy, catalog, and Zsh environment health."
    )

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let correlationID = UUID()
        do {
            let context = try ReadOnlyRuntimeContext(processRole: .cli, correlationID: correlationID)
            defer { context.close() }

            let (payload, envelope) = try await ReadOnlyOperations.inspectEnvironment(
                context: context,
                includeVulns: true
            )
            if json {
                var data = envelope.data
                data.append(0x0A)
                CLIOutputWriter.writeStandardOutput(data)
            } else {
                let brewVer = payload.homebrew.version ?? "not installed"
                let vfoxVer = payload.vfox.version ?? "not installed"
                let lines = [
                    "CmdRack \(payload.version)",
                    "Homebrew: \(payload.homebrew.status.rawValue) (\(brewVer))",
                    "vfox: \(payload.vfox.installed ? "installed" : "not installed") (\(vfoxVer))",
                    "Xcode CLT: \(payload.xcodeCLT.installed ? "installed" : "not installed")",
                    "Proxy mode: \(payload.proxy.mode.rawValue)",
                    "Zsh init order: \(payload.zsh.initOrderStatus.rawValue)",
                    "Catalog ready: \(envelope.catalogReady) (stale: \(envelope.stale), degraded: \(envelope.degraded))",
                ]
                CLIOutputWriter.writeStandardOutputLine(lines.joined(separator: "\n"))
            }
        } catch {
            throw CLIOutputWriter.emitRackError(error, json: json, correlationID: correlationID)
        }
    }
}

struct SearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search Homebrew and vfox catalogs with runtime guardrail classification."
    )

    @Argument(help: "Query string.")
    var query: String

    @Option(name: .long, help: "Maximum number of results to return (default: 10).")
    var limit: Int = 10

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let correlationID = UUID()
        do {
            let context = try ReadOnlyRuntimeContext(processRole: .cli, correlationID: correlationID)
            defer { context.close() }

            let (payload, envelope) = try await ReadOnlyOperations.searchAndClassify(
                context: context,
                rawQuery: query,
                limit: limit,
                maxAllowedLimit: 50
            )
            if json {
                var data = envelope.data
                data.append(0x0A)
                CLIOutputWriter.writeStandardOutput(data)
            } else {
                var lines: [String] = []
                if let guidance = payload.queryClassification.redirectGuidance {
                    lines.append("Guardrail: \(guidance)")
                }
                if payload.items.isEmpty {
                    lines.append("No matches found for '\(payload.query)' (catalog_ready=\(envelope.catalogReady)).")
                } else {
                    for item in payload.items {
                        let descSuffix = item.desc.isEmpty ? "" : " - \(item.desc)"
                        lines.append("[\(item.owner.rawValue)/\(item.kind)] \(item.token)\(descSuffix)")
                    }
                }
                CLIOutputWriter.writeStandardOutputLine(lines.joined(separator: "\n"))
            }
        } catch let error as RackError {
            throw CLIOutputWriter.emitRackError(error, json: json, correlationID: correlationID)
        } catch let validation as CLIValidationFailure {
            throw CLIOutputWriter.emitFailure(
                code: validation.code,
                message: validation.message,
                recovery: validation.recovery,
                exitCode: validation.exitCode,
                json: json,
                correlationID: correlationID
            )
        }
    }
}

struct PlanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Create a pure-intent dry-run plan and return a cmdrack://review-plan deep link."
    )

    @Option(name: .long, help: "Action type (install|upgrade|uninstall|switch-sdk).")
    var action: String = "install"

    @Option(name: .long, parsing: .upToNextOption, help: "Target package or SDK names.")
    var target: [String] = []

    @Option(name: .long, help: "Optional target SDK version.")
    var version: String?

    @Option(name: .long, help: "Optional project directory path for switch-sdk.")
    var project: String?

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let correlationID = UUID()
        do {
            let context = try ReadOnlyRuntimeContext(processRole: .cli, correlationID: correlationID)
            defer { context.close() }

            let (payload, envelope) = try ReadOnlyOperations.createActionPlan(
                context: context,
                actionRaw: action,
                targets: target,
                version: version,
                projectPath: project,
                source: .cli
            )
            if json {
                var data = envelope.data
                data.append(0x0A)
                CLIOutputWriter.writeStandardOutput(data)
            } else {
                var lines = [
                    "Plan ID: \(payload.planID)",
                    "Review link: \(payload.deepLink)",
                    "Operations: \(payload.operations.count)",
                ]
                for redirect in payload.guardrailRedirects {
                    lines.append("Guardrail: \(redirect.guidance)")
                }
                for command in payload.suggestedCLICommands {
                    lines.append("CLI: \(command)")
                }
                CLIOutputWriter.writeStandardOutputLine(lines.joined(separator: "\n"))
            }
        } catch let error as RackError {
            throw CLIOutputWriter.emitRackError(error, json: json, correlationID: correlationID)
        } catch let validation as CLIValidationFailure {
            throw CLIOutputWriter.emitFailure(
                code: validation.code,
                message: validation.message,
                recovery: validation.recovery,
                exitCode: validation.exitCode,
                json: json,
                correlationID: correlationID
            )
        }
    }
}

struct SkillCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Export Coding Agent SKILL.md rules.",
        subcommands: [Export.self]
    )

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Write SKILL.md to stdout (or --output path)."
        )

        @Option(name: .long, help: "Optional output file path.")
        var output: String?

        func run() async throws {
            let correlationID = UUID()
            do {
                let paths = ReadOnlyRuntimeContext.resolveAppPaths()
                let adapter = AIClientConfigAdapter(paths: paths)
                let content = adapter.exportSkillMarkdown()
                let payload = Data(content.utf8)

                if let outputPath = output {
                    let trimmed = outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw CLIValidationFailure(
                            code: "invalid_arguments",
                            message: "Output path must not be empty.",
                            recovery: "Provide a valid file path for --output or omit it to write to stdout."
                        )
                    }
                    let outputURL = URL(fileURLWithPath: trimmed).standardizedFileURL
                    let status = UnsafeDarwinBridge.inspectPath(outputURL.path)
                    if status.exists && status.isSymlink {
                        let destination =
                            (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: outputURL.path)) ?? ""
                        throw RackError.configSymlinkDetected(path: outputURL.path, target: destination)
                    }
                    let parentDir = outputURL.deletingLastPathComponent()
                    do {
                        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    } catch {
                        throw RackError.ioError(path: parentDir.path, detail: error.localizedDescription)
                    }
                    try UnsafeDarwinBridge.createSecureFileAtomically(
                        atPath: outputURL.path,
                        permissions: 0o600,
                        contents: payload
                    )
                } else {
                    CLIOutputWriter.writeStandardOutput(payload)
                }
            } catch let error as RackError {
                throw CLIOutputWriter.emitRackError(error, json: false, correlationID: correlationID)
            } catch let validation as CLIValidationFailure {
                throw CLIOutputWriter.emitFailure(
                    code: validation.code,
                    message: validation.message,
                    recovery: validation.recovery,
                    exitCode: validation.exitCode,
                    json: false,
                    correlationID: correlationID
                )
            }
        }
    }
}

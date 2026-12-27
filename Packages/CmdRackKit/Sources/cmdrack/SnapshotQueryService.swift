import Foundation
import RackCore

/// Zero-subprocess aggregate query engine backed by `ReadOnlyPoolManager` (`catalog.db` v3 + `state.db` v2).
/// Falls back to pure-Swift disk scanners (`BrewReceiptScanner`, `VfoxDiskInventoryScanner`) with `stale: true`
/// when `catalog.db` does not exist yet (zero DB writes, zero subprocesses).
struct SnapshotQueryService: Sendable {
    let paths: AppPaths
    let poolManager: ReadOnlyPoolManager
    let nowProvider: @Sendable () -> Date

    init(paths: AppPaths, poolManager: ReadOnlyPoolManager, nowProvider: @escaping @Sendable () -> Date = Date.init) {
        (self.paths, self.poolManager, self.nowProvider) = (paths, poolManager, nowProvider)
    }

    func inspectEnvironment(
        includeVulns: Bool = true,
        correlationID: UUID = UUID()
    ) throws(RackError) -> (payload: StatusPayload, envelope: EncodedEnvelopeResult) {
        let now = nowProvider()
        let brewInstalled = UnsafeDarwinBridge.inspectPath(paths.homebrewExecutableURL.path).exists
        let brewWritable = brewInstalled && FileManager.default.isWritableFile(atPath: paths.homebrewPrefixURL.path)
        let vfoxInstalled = UnsafeDarwinBridge.inspectPath(paths.vfoxExecutableURL.path).exists
        let cltInstalled = UnsafeDarwinBridge.inspectPath("/Library/Developer/CommandLineTools/usr/bin/clang").exists

        return try poolManager.withStores { (catalogStore, stateStore, catalogReady, stateReady) throws(RackError) in
            let formulaCount = catalogReady ? ((try? catalogStore.catalogCount(kind: .formula)) ?? 0) : 0
            let caskCount = catalogReady ? ((try? catalogStore.catalogCount(kind: .cask)) ?? 0) : 0
            let dbInstalled = catalogReady ? ((try? catalogStore.listInstalledInventory()) ?? []) : []
            let dbVfoxPlugins = catalogReady ? ((try? catalogStore.listVfoxPlugins()) ?? []) : []
            let launchAliases = stateReady ? ((try? stateStore.listLaunchAliases()) ?? []) : []
            let syncRecords = catalogReady ? ((try? catalogStore.listSyncStates()) ?? []) : []
            let cooldownSeconds =
                (try? stateStore.brewCatalogCooldownSeconds()) ?? StateStore.defaultBrewCatalogCooldownSeconds

            let effectiveCatalogReady =
                catalogReady && (formulaCount > 0 || caskCount > 0 || !dbVfoxPlugins.isEmpty || !dbInstalled.isEmpty)
            let installedCount =
                effectiveCatalogReady
                ? dbInstalled.count : BrewReceiptScanner(paths: paths).scan(now: now).inventory.count
            let outdatedCount = effectiveCatalogReady ? dbInstalled.count(where: \.outdated) : 0
            let vfoxPluginCount =
                effectiveCatalogReady
                ? dbVfoxPlugins.count : VfoxDiskInventoryScanner(paths: paths).scan().installedPlugins.count

            let syncSummaries = syncRecords.map { rec in
                SyncStateSummary(
                    source: rec.source, lastOKAt: rec.lastOKAt,
                    lastError: rec.lastError.map { CLIOutputWriter.sanitizeAndRedact($0, maxLength: 160) },
                    recordCount: rec.recordCount, schemaFallbackUsed: rec.schemaFallbackUsed,
                    isStale: rec.lastOKAt.map { now.timeIntervalSince($0) > TimeInterval(cooldownSeconds) } ?? true
                )
            }
            let stale =
                !effectiveCatalogReady
                || syncSummaries.isEmpty
                || syncSummaries.contains { $0.isStale || $0.lastError != nil || $0.schemaFallbackUsed }
            let degraded = !effectiveCatalogReady || !brewInstalled || !vfoxInstalled
            let proxyMode = stateReady ? ((try? stateStore.proxyMode()) ?? .disabled) : .disabled
            let brewEnvConfig = try? BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
            let brewEnvConfigured = brewEnvConfig?.mode == .manual
            let (overrideWarningCount, systemEnvTakesPriority) = Self.readSystemBrewEnvOverrides(paths: paths)
            let vfoxProxyEnabled = Self.readVfoxProxyEnabled(paths: paths)
            let diagnostics = ReadOnlyOperations.buildDiagnosticsSummary(
                catalogStore: catalogStore, includeVulns: includeVulns
            )
            let scan = try? ShellConfigStore(paths: paths).scanStartupChain()
            let zshSummary = ZshStatusSummary(
                initOrderStatus: scan?.initOrderStatus ?? .bothMissing, hasManagedFence: scan?.hasManagedFence ?? false,
                conflictCount: scan?.conflicts.count ?? 0,
                conflicts: (scan?.conflicts ?? []).prefix(ReadOnlyOperations.maxZshConflictCount).map {
                    ZshConflictSummary(manager: $0.manager, fileRole: $0.fileRole, lineNumber: $0.lineNumber)
                },
                diagnosticSummary: CLIOutputWriter.sanitizeAndRedact(
                    scan?.diagnosticSummary ?? "Zsh startup chain scan unavailable.",
                    maxLength: ReadOnlyOperations.maxUntrustedDescLength))
            let payload = StatusPayload(
                version: RackCoreInfo.version,
                homebrew: HomebrewStatusSummary(
                    status: brewInstalled ? .ready : .notInstalled, version: nil, prefixWritable: brewWritable
                ),
                vfox: VfoxStatusSummary(installed: vfoxInstalled, version: nil),
                xcodeCLT: XcodeCLTStatusSummary(
                    installed: cltInstalled,
                    developerDirectory: cltInstalled ? "/Library/Developer/CommandLineTools" : nil
                ),
                proxy: ProxyStatusSummary(
                    mode: proxyMode, brewEnvConfigured: brewEnvConfigured, vfoxProxyEnabled: vfoxProxyEnabled,
                    systemOverrideWarningCount: overrideWarningCount, systemEnvTakesPriority: systemEnvTakesPriority
                ),
                zsh: zshSummary,
                catalog: CatalogStatusSummary(
                    catalogDatabaseReady: catalogReady, stateDatabaseReady: stateReady,
                    formulaCount: formulaCount, caskCount: caskCount, installedCount: installedCount,
                    outdatedCount: outdatedCount, vfoxPluginCount: vfoxPluginCount,
                    launchAliasCount: launchAliases.count
                ),
                syncStates: syncSummaries, diagnostics: diagnostics
            )
            let (encoded, truncated) = try ReadOnlyOperations.encodeStatusWithinBudget(
                payload: payload, correlationID: correlationID, stale: stale,
                catalogReady: effectiveCatalogReady, degraded: degraded
            )
            let summary =
                "status brew=\(payload.homebrew.status.rawValue) vfox=\(vfoxInstalled) "
                + "catalog_ready=\(effectiveCatalogReady) degraded=\(degraded)"
            return (
                payload,
                EncodedEnvelopeResult(
                    data: encoded, ok: true, catalogReady: effectiveCatalogReady,
                    degraded: degraded, stale: stale, truncated: truncated, summary: summary, errorCode: nil
                )
            )
        }
    }

    func searchAndClassify(
        rawQuery: String, limit: Int = 10, maxAllowedLimit: Int = 20, correlationID: UUID = UUID()
    ) throws -> (payload: SearchPayload, envelope: EncodedEnvelopeResult) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw CLIValidationFailure(
                code: "invalid_arguments", message: "Search query must not be empty.",
                recovery: "Provide a non-empty package or runtime search query."
            )
        }
        guard limit > 0 else {
            throw CLIValidationFailure(
                code: "invalid_arguments", message: "Search limit must be greater than zero.",
                recovery: "Pass a positive integer for limit (1...\(maxAllowedLimit))."
            )
        }
        let effectiveLimit = min(limit, max(1, maxAllowedLimit))
        let probeLimit = max(effectiveLimit + 1, maxAllowedLimit + 1)

        return try poolManager.withStores { (catalogStore, stateStore, catalogReady, _) throws(RackError) in
            let brewCount = catalogReady ? ((try? catalogStore.catalogCount()) ?? 0) : 0
            let allPlugins = catalogReady ? ((try? catalogStore.listVfoxPlugins()) ?? []) : []
            let pluginNames = Set(allPlugins.map { $0.name.lowercased() })
            let effectiveReady = catalogReady && (brewCount > 0 || !allPlugins.isEmpty)
            let queryClass = ReadOnlyOperations.buildQueryOwnershipSummary(token: query, availablePlugins: pluginNames)
            let (items, totalMatched, stale) = try Self.collectSearchItems(
                paths: paths, catalogStore: catalogStore, stateStore: stateStore, query: query,
                effectiveLimit: effectiveLimit, probeLimit: probeLimit, effectiveReady: effectiveReady,
                allPlugins: allPlugins, pluginNames: pluginNames, now: nowProvider()
            )
            let clamped = Array(items.prefix(effectiveLimit))
            let initiallyTruncated = totalMatched > clamped.count
            let echoedQuery = CLIOutputWriter.sanitizeAndRedact(query, maxLength: 120)
            let encoded = try ResponseBudgetEnforcer.encodeListWithinBudget(
                items: clamped, maxBytes: ResponseBudgetEnforcer.maxResponseBytes,
                correlationID: correlationID, stale: stale, catalogReady: effectiveReady,
                degraded: !effectiveReady, initiallyTruncated: initiallyTruncated
            ) {
                SearchPayload(
                    query: echoedQuery, queryClassification: queryClass, totalMatched: totalMatched, items: $0)
            }
            let decoded = try? ActionPlan.makeJSONDecoder().decode(
                CLIResponseEnvelope<SearchPayload>.self, from: encoded)
            let payload =
                decoded?.data
                ?? SearchPayload(
                    query: echoedQuery, queryClassification: queryClass, totalMatched: totalMatched, items: clamped
                )
            let shortQuery = CLIOutputWriter.sanitizeAndRedact(query, maxLength: 40)
            let summary =
                "search query='\(shortQuery)' matched=\(totalMatched) returned=\(payload.items.count) "
                + "degraded=\(!effectiveReady)"
            return (
                payload,
                EncodedEnvelopeResult(
                    data: encoded, ok: true, catalogReady: effectiveReady, degraded: !effectiveReady,
                    stale: stale, truncated: decoded?.truncated ?? initiallyTruncated, summary: summary, errorCode: nil
                )
            )
        }
    }

    func inventory(
        scopeRaw: String?, filterRaw: String?, limit: Int = 30, offset: Int = 0, correlationID: UUID = UUID()
    ) throws -> (payload: InventoryPayload, envelope: EncodedEnvelopeResult) {
        let now = nowProvider()
        let result = try poolManager.withStores {
            (catalogStore, stateStore, catalogReady, stateReady) throws(RackError) in
            Result {
                try ReadOnlyOperations.inventory(
                    paths: paths, catalogStore: catalogStore, stateStore: stateStore,
                    catalogReady: catalogReady, stateReady: stateReady, correlationID: correlationID,
                    scopeRaw: scopeRaw, filterRaw: filterRaw, limit: limit, offset: offset, now: now
                )
            }
        }
        return try result.get()
    }

    private static func makeBrewSearchItem(
        kind: PackageKind, token: String, displayName: String, desc: String, version: String, tap: String?,
        installed: Bool, installedVersion: String?, outdated: Bool, hasPkgArtifact: Bool, pluginNames: Set<String>
    ) -> SearchItemPayload {
        let cls =
            kind == .formula
            ? RuntimeGuardrail.classify(formulaToken: token, availablePlugins: pluginNames)
            : OwnershipClassification(
                formulaToken: token, normalizedBaseToken: token.lowercased(), owner: .brew, reason: .notLanguageRuntime)
        return SearchItemPayload(
            kind: kind.rawValue, token: token, displayName: displayName, desc: desc, version: version, tap: tap,
            installed: installed, installedVersion: installedVersion, outdated: outdated,
            hasPkgArtifact: hasPkgArtifact, owner: cls.owner, vfoxPlugin: cls.vfoxPlugin,
            guardrailReason: cls.reason, redirectGuidance: ReadOnlyOperations.makeRedirectGuidance(for: cls))
    }

    private static func collectSearchItems(
        paths: AppPaths, catalogStore: CatalogStore, stateStore: StateStore, query: String,
        effectiveLimit: Int, probeLimit: Int, effectiveReady: Bool,
        allPlugins: [VfoxPluginRecord], pluginNames: Set<String>, now: Date
    ) throws(RackError) -> ([SearchItemPayload], Int, Bool) {
        if !effectiveReady {
            let needle = query.lowercased()
            let disk = BrewReceiptScanner(paths: paths).scan(now: now).inventory
                .filter { $0.token.lowercased().contains(needle) }
            let mapped = disk.prefix(effectiveLimit).map {
                makeBrewSearchItem(
                    kind: $0.kind, token: $0.token, displayName: $0.token, desc: "", version: $0.installedVersion,
                    tap: $0.tap, installed: true, installedVersion: $0.installedVersion, outdated: false,
                    hasPkgArtifact: false, pluginNames: [])
            }
            return (Array(mapped), disk.count, true)
        }
        let syncs = (try? catalogStore.listSyncStates()) ?? []
        let cooldown = (try? stateStore.brewCatalogCooldownSeconds()) ?? StateStore.defaultBrewCatalogCooldownSeconds
        let stale =
            syncs.isEmpty
            || syncs.contains {
                guard $0.lastError == nil, !$0.schemaFallbackUsed, let lastOK = $0.lastOKAt else { return true }
                return now.timeIntervalSince(lastOK) > TimeInterval(cooldown)
            }
        let brewMatches = try catalogStore.search(query: query, limit: probeLimit)
        let foldedQuery = query.lowercased()
        let vfoxMatches = allPlugins.filter {
            $0.name.lowercased().contains(foldedQuery) || $0.description.lowercased().contains(foldedQuery)
        }
        var seen: Set<String> = []
        let uniqueVfox = vfoxMatches.filter { seen.insert($0.name.lowercased()).inserted }
        var items = brewMatches.prefix(effectiveLimit).map { m in
            makeBrewSearchItem(
                kind: m.record.kind, token: m.record.token,
                displayName: CLIOutputWriter.sanitizeAndRedact(m.record.displayName, maxLength: 100),
                desc: CLIOutputWriter.sanitizeAndRedact(
                    m.record.desc, maxLength: ReadOnlyOperations.maxUntrustedDescLength),
                version: m.record.version, tap: m.record.tap, installed: m.isInstalled,
                installedVersion: m.installedVersion, outdated: m.outdated, hasPkgArtifact: m.record.hasPkgArtifact,
                pluginNames: pluginNames)
        }
        let existingKeys = Set(items.map { "\($0.kind):\($0.token.lowercased())" })
        for plugin in uniqueVfox where items.count < effectiveLimit {
            guard !existingKeys.contains("vfox_plugin:\(plugin.name.lowercased())") else { continue }
            guard Self.isSafePluginName(plugin.name) else { continue }
            let primaryDir = paths.vfoxPluginsDirURL.appendingPathComponent(plugin.name, isDirectory: true)
            let legacyDir = paths.vfoxLegacyPluginsDirURL.appendingPathComponent(plugin.name, isDirectory: true)
            let isInstalled =
                UnsafeDarwinBridge.inspectPath(primaryDir.path).exists
                || UnsafeDarwinBridge.inspectPath(legacyDir.path).exists
            items.append(
                SearchItemPayload(
                    kind: "vfox_plugin", token: plugin.name, displayName: plugin.name,
                    desc: CLIOutputWriter.sanitizeAndRedact(
                        plugin.description, maxLength: ReadOnlyOperations.maxUntrustedDescLength
                    ),
                    version: "", tap: nil, installed: isInstalled,
                    installedVersion: nil, outdated: false, hasPkgArtifact: false, owner: .vfox,
                    vfoxPlugin: plugin.name, guardrailReason: .managedLanguageRuntime,
                    redirectGuidance: "Manage '\(plugin.name)' runtime versions via vfox."
                )
            )
        }
        return (items, brewMatches.count + uniqueVfox.count, stale)
    }

    private static func isSafePluginName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
            !name.contains("/"), !name.contains("\\"), !name.contains(".."), !name.contains("\0")
        else {
            return false
        }
        return true
    }

    private static func readSystemBrewEnvOverrides(paths: AppPaths)
        -> (warningCount: Int, systemEnvTakesPriority: Bool)
    {
        let envPriority = paths.environment["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
        var warningCount = 0
        var filePriority = false
        let overrideKeys = Set(BrewEnvPatcher.proxyKeys).union(["ftp_proxy"])
        for url in paths.systemBrewEnvURLs {
            guard let entries = try? BrewEnvPatcher.readEntries(from: url), !entries.isEmpty else { continue }
            if entries["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1" {
                filePriority = true
            }
            let hasProxyKey = entries.keys.contains {
                overrideKeys.contains($0) && !(entries[$0] ?? "").isEmpty
            }
            if hasProxyKey {
                warningCount += 1
            }
        }
        return (warningCount, envPriority || filePriority)
    }

    private static func readVfoxProxyEnabled(paths: AppPaths) -> Bool {
        let configURL = paths.vfoxConfigFileURL
        let status = UnsafeDarwinBridge.inspectPath(configURL.path)
        guard status.exists, !status.isSymlink,
            let text = try? String(contentsOf: configURL, encoding: .utf8)
        else {
            return false
        }
        var inProxy = false
        var proxyIndent = -1
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lineStr = String(rawLine)
            let stripped =
                lineStr.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init) ?? ""
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = lineStr.prefix(while: { $0 == " " || $0 == "\t" }).count
            if !inProxy {
                if trimmed == "proxy:" {
                    inProxy = true
                    proxyIndent = indent
                }
                continue
            }
            if indent <= proxyIndent {
                inProxy = trimmed == "proxy:"
                proxyIndent = inProxy ? indent : -1
                continue
            }
            if trimmed.hasPrefix("enable:") {
                let value = String(trimmed.dropFirst("enable:".count))
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .lowercased()
                return value == "true" || value == "1" || value == "yes"
            }
        }
        return false
    }
}

import ArgumentParser
import Foundation
import RackCore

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

}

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
            let (paths, _) = ReadOnlyRuntimeContext.sanitizedEnvironment(for: ProcessInfo.processInfo.environment)
            let poolManager = ReadOnlyPoolManager(paths: paths)
            defer { poolManager.closeAll() }
            let snapshotService = SnapshotQueryService(paths: paths, poolManager: poolManager)

            let (payload, envelope) = try snapshotService.inspectEnvironment(
                includeVulns: true,
                correlationID: correlationID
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

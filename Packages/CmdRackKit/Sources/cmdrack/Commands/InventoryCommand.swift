import ArgumentParser
import Foundation
import RackCore

extension ReadOnlyOperations {

    // MARK: 3. Inventory (`inventory` / `rack_inventory`)

    static func inventory(
        paths: AppPaths,
        catalogStore: CatalogStore,
        stateStore: StateStore,
        catalogReady: Bool,
        stateReady: Bool,
        correlationID: UUID,
        scopeRaw: String?,
        filterRaw: String?,
        limit: Int,
        offset: Int,
        now: Date = Date()
    ) throws -> (payload: InventoryPayload, envelope: EncodedEnvelopeResult) {
        let scope: InventoryScope
        if let scopeRaw, !scopeRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = scopeRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let parsed = InventoryScope(rawValue: normalized) else {
                throw CLIValidationFailure(
                    code: "invalid_arguments",
                    message: "Unsupported inventory scope '\(scopeRaw)'.",
                    recovery: "Use one of: all, brew, vfox, aliases, services, taps."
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

        let installedBrew =
            catalogReady
            ? ((try? catalogStore.listInstalledInventory()) ?? [])
            : BrewReceiptScanner(paths: paths).scan(now: now).inventory
        let aliases = stateReady ? ((try? stateStore.listLaunchAliases()) ?? []) : []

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
            let dbSDKs = catalogReady ? ((try? catalogStore.vfoxSnapshots.listInstalledSDKs()) ?? []) : []
            let rawSDKs = dbSDKs.isEmpty ? VfoxDiskInventoryScanner(paths: paths).scan().sdkRecords : dbSDKs
            let grouped = Dictionary(grouping: rawSDKs, by: \.sdk)
            for sdkName in grouped.keys.sorted() {
                let records = grouped[sdkName] ?? []
                var seenVersions: Set<String> = []
                let sanitizedVersions = records.compactMap { rec -> String? in
                    let clean = CLIOutputWriter.sanitizeAndRedact(rec.version, maxLength: 40)
                    return seenVersions.insert(clean).inserted ? clean : nil
                }
                let activeRecord = records.first { $0.scope != nil }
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
                            name: sdkName,
                            version: activeRecord.map { CLIOutputWriter.sanitizeAndRedact($0.version, maxLength: 40) },
                            installedVersions: cappedVersions,
                            installedVersionsTruncated: versionsTruncated ? true : nil,
                            installedVersionsTotalCount: versionsTruncated ? sanitizedVersions.count : nil,
                            outdated: nil,
                            tap: nil,
                            scope: activeRecord?.scope,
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

        if scope == .services {
            let details = catalogReady ? ((try? catalogStore.brewCatalog.detailsWithServiceMeta()) ?? []) : []
            let mgr = BrewLaunchdServiceManager(
                paths: paths, commandRunner: StructuredPipeRunner(processRole: .cli, paths: paths)
            )
            for svc in mgr.discoverServices(catalogDetails: details) {
                combined.append(
                    InventoryCandidate(
                        item: InventoryItemPayload(
                            engine: "brew", kind: svc.plistKind.rawValue, name: svc.formula, version: nil,
                            installedVersions: nil, outdated: nil, tap: nil, scope: svc.label,
                            targetPath: CLIOutputWriter.sanitizeAndRedact(
                                svc.plistURL.path, maxLength: maxUntrustedDescLength
                            ),
                            caskToken: nil, enabled: svc.hasCustomEnv
                        ),
                        fullTargetPath: svc.plistURL.path
                    )
                )
            }
        }

        var tapsScanFailed = false
        if scope == .taps {
            let taps: [BrewTapRecord]
            do {
                taps = try BrewTapAndTrustManager(paths: paths).scanInstalledTaps()
            } catch {
                taps = []
                tapsScanFailed = true
            }
            for tap in taps {
                let kind = tap.isOfficial ? "official_tap" : (tap.isPartiallyTrusted ? "partially_trusted_tap" : "tap")
                let trustLabel = tap.isTrusted ? "trusted" : (tap.isPartiallyTrusted ? "partial" : "untrusted")
                let remote = tap.remoteURL.map {
                    CLIOutputWriter.sanitizeAndRedact($0, maxLength: maxUntrustedDescLength)
                }
                let sanitizedItems = tap.trustedItems.map { CLIOutputWriter.sanitizeAndRedact($0, maxLength: 80) }
                let itemsTruncated = sanitizedItems.count > maxInstalledVersionsPerSDK
                let cappedItems =
                    itemsTruncated ? Array(sanitizedItems.prefix(maxInstalledVersionsPerSDK)) : sanitizedItems
                combined.append(
                    InventoryCandidate(
                        item: InventoryItemPayload(
                            engine: "brew", kind: kind, name: tap.name, version: nil,
                            installedVersions: cappedItems.isEmpty ? nil : cappedItems,
                            installedVersionsTruncated: itemsTruncated ? true : nil,
                            installedVersionsTotalCount: itemsTruncated ? sanitizedItems.count : nil,
                            outdated: nil, tap: tap.tapReference, scope: trustLabel,
                            targetPath: remote, caskToken: nil, enabled: tap.isTrusted
                        ),
                        fullTargetPath: tap.remoteURL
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
        case .vfox, .services:
            degraded = false
        case .taps:
            degraded = tapsScanFailed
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
            correlationID: correlationID,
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
                correlationID: correlationID,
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

}

struct InventoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inventory",
        abstract: "List installed Homebrew packages, vfox SDKs, and quick-launch aliases."
    )

    @Option(name: .long, help: "Inventory scope (all|brew|vfox|aliases|services|taps).")
    var scope: String = "all"

    @Option(name: .long, help: "Optional substring filter.")
    var filter: String?

    @Option(name: .long, help: "Page size (default: 30, max: 50).")
    var limit: Int = 30

    @Option(name: .long, help: "Pagination offset (default: 0).")
    var offset: Int = 0

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let correlationID = UUID()
        do {
            let (paths, _) = ReadOnlyRuntimeContext.sanitizedEnvironment(for: ProcessInfo.processInfo.environment)
            let poolManager = ReadOnlyPoolManager(paths: paths)
            defer { poolManager.closeAll() }
            let snapshotService = SnapshotQueryService(paths: paths, poolManager: poolManager)
            let (payload, envelope) = try snapshotService.inventory(
                scopeRaw: scope, filterRaw: filter, limit: limit, offset: offset, correlationID: correlationID
            )
            if json {
                var data = envelope.data
                data.append(0x0A)
                CLIOutputWriter.writeStandardOutput(data)
            } else if payload.items.isEmpty {
                CLIOutputWriter.writeStandardOutputLine("No installed items found (scope=\(payload.scope.rawValue)).")
            } else {
                let lines = payload.items.map { item in
                    let ver = item.version.map { " \($0)" } ?? ""
                    return "[\(item.engine)/\(item.kind)] \(item.name)\(ver)"
                }
                CLIOutputWriter.writeStandardOutputLine(lines.joined(separator: "\n"))
            }
        } catch let error as RackError {
            throw CLIOutputWriter.emitRackError(error, json: json, correlationID: correlationID)
        } catch let validation as CLIValidationFailure {
            throw CLIOutputWriter.emitFailure(
                code: validation.code, message: validation.message, recovery: validation.recovery,
                exitCode: validation.exitCode, json: json, correlationID: correlationID
            )
        }
    }
}

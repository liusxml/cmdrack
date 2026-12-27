import ArgumentParser
import Foundation
import RackCore

extension ReadOnlyOperations {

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
            let (paths, _) = ReadOnlyRuntimeContext.sanitizedEnvironment(for: ProcessInfo.processInfo.environment)
            let poolManager = ReadOnlyPoolManager(paths: paths)
            defer { poolManager.closeAll() }
            let snapshotService = SnapshotQueryService(paths: paths, poolManager: poolManager)

            let (payload, envelope) = try snapshotService.searchAndClassify(
                rawQuery: query,
                limit: limit,
                maxAllowedLimit: 50,
                correlationID: correlationID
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

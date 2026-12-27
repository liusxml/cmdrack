import Foundation
import RackCore

extension ReadOnlyOperations {

    static func buildQueryOwnershipSummary(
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

    static func makeRedirectGuidance(for classification: OwnershipClassification) -> String? {
        guard classification.shouldRedirectToVfox, let plugin = classification.vfoxPlugin else {
            return nil
        }
        return "Language runtime owned by vfox: manage with plugin '\(plugin)' instead of Homebrew."
    }

    static func buildDiagnosticsSummary(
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

    static func compactInventoryItem(_ item: InventoryItemPayload) -> InventoryItemPayload {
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

    static func encodeStatusWithinBudget(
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

    static func encodePlanWithinBudget(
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

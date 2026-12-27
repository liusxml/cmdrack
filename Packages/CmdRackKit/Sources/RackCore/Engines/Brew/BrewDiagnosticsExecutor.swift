import Foundation

extension BrewService {

    // MARK: - Installed Inventory & Diagnostics (SWR Cached)

    /// Executes `brew info --installed --json=v2` (`32 MB` capture limit), parses installed formulae,
    /// casks, and resolved `.app` paths (respecting `paths.homebrewCaskAppDirURL`), replaces
    /// `installed_inventory`, updates `sync_state(.brewInstalled)`, and publishes `.brewInventoryChanged`.
    @discardableResult
    public func refreshInstalledInventory() async throws(RackError) -> [InstalledInventoryRecord] {
        let output = try await runBrewCommand(
            arguments: ["info", "--installed", "--json=v2"],
            outputByteLimit: CommandSpec.defaultOutputByteLimit
        )
        let payload = try Self.decodeBrewInfoPayload(from: output.stdout, source: "brew info --installed --json=v2")
        let now = nowProvider()

        var records: [InstalledInventoryRecord] = []
        records.reserveCapacity(payload.formulae.count + payload.casks.count)

        for formula in payload.formulae {
            records.append(formula.toInstalledInventoryRecord(updatedAt: now))
        }
        for cask in payload.casks {
            records.append(cask.toInstalledInventoryRecord(paths: paths, updatedAt: now))
        }

        try catalogStore.replaceInstalledInventory(records)
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .brewInstalled,
                endpointURL: paths.homebrewExecutableURL.path,
                etag: nil,
                lastOKAt: now,
                lastError: nil,
                durationMS: output.durationMS,
                recordCount: records.count,
                schemaFallbackUsed: false
            )
        )
        await eventBus.publish(.brewInventoryChanged(timestamp: now))
        return records
    }

    /// Queries outdated formulae and casks via `brew outdated --json=v2`.
    public func outdatedSummary(targets: [String] = []) async throws(RackError) -> BrewOutdatedSummary {
        for target in targets {
            try Self.validatePackageTarget(target, action: "outdated")
        }
        let arguments = ["outdated", "--json=v2"] + targets
        let output = try await runBrewCommand(
            arguments: arguments,
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "brew \(arguments.joined(separator: " "))",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }
        return try Self.decodeJSON(BrewOutdatedSummary.self, from: output.stdout, source: "brew outdated --json=v2")
    }

    internal static let allowedVulnerabilitySeverities: Set<String> = ["low", "medium", "high", "critical"]

    internal static func validatedVulnerabilitySeverity(
        _ severity: String?,
        command: String
    ) throws(RackError) -> String? {
        guard let raw = Self.nonEmptyTrimmed(severity) else {
            return nil
        }
        let lowered = raw.lowercased()
        guard allowedVulnerabilitySeverities.contains(lowered) else {
            throw .commandFailed(
                command: command,
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Invalid vulnerability severity '\(CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 32))'. Expected one of: low, medium, high, critical."
            )
        }
        return lowered
    }

    /// Runs `brew vulns --json` (`acceptedExitCodes = [0, 1]`), stores the SWR `DiagnosticSnapshot`,
    /// and publishes `.diagnosticsUpdated(source: .brewVulns, ...)`.
    @discardableResult
    public func vulnsSummary(
        severity: String? = nil,
        fixAvailableOnly: Bool = false
    ) async throws(RackError) -> BrewVulnsReport {
        var arguments = ["vulns", "--json"]
        let normalizedSeverity = try Self.validatedVulnerabilitySeverity(severity, command: "brew vulns --json")
        if let normalizedSeverity {
            arguments.append("--severity=\(normalizedSeverity)")
        }
        if fixAvailableOnly {
            arguments.append("--fix-available")
        }
        let isFiltered = normalizedSeverity != nil || fixAvailableOnly

        let output = try await runBrewCommand(
            arguments: arguments,
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "brew \(arguments.joined(separator: " "))",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }

        let rawDTO = try Self.decodeJSON(BrewVulnsWireDTO.self, from: output.stdout, source: "brew vulns --json")
        let now = nowProvider()
        let report = BrewVulnsReport(
            findings: rawDTO.findings,
            checked: rawDTO.checked,
            complete: rawDTO.complete,
            outdatedWithoutSBOM: rawDTO.outdatedWithoutSBOM,
            skippedFormulae: rawDTO.skippedFormulae,
            unscannedFormulae: rawDTO.unscannedFormulae,
            unscannedFormulaeReasons: rawDTO.unscannedFormulaeReasons,
            updatedAt: now
        )

        if !isFiltered {
            let payloadJSON = try Self.encodeJSONString(report, source: "BrewVulnsReport")
            try catalogStore.upsertDiagnosticSnapshot(
                DiagnosticSnapshot(
                    source: .brewVulns,
                    payloadJSON: payloadJSON,
                    ok: report.ok,
                    updatedAt: now
                )
            )
            await eventBus.publish(.diagnosticsUpdated(source: .brewVulns, ok: report.ok, timestamp: now))
        }
        return report
    }

    /// Runs `brew doctor --json` (`acceptedExitCodes = [0, 1]`) with graceful plain-text `brew doctor`
    /// fallback when `--json` fails or outputs invalid JSON, persists the SWR `DiagnosticSnapshot`,
    /// and publishes `.diagnosticsUpdated(source: .brewDoctor, ...)`.
    @discardableResult
    public func doctorReport() async throws(RackError) -> BrewDoctorReport {
        let now = nowProvider()
        let report: BrewDoctorReport

        if let jsonOutput = try? await runBrewCommand(arguments: ["doctor", "--json"], acceptedExitCodes: [0, 1]),
            let parsed = try? JSONDecoder().decode(BrewDoctorWireDTO.self, from: jsonOutput.stdout)
        {
            let sanitizedFindings = parsed.findings.map { finding in
                BrewDoctorFinding(
                    text: Self.stripANSIAndRedact(finding.text),
                    tier: finding.tier,
                    affects: finding.affects,
                    links: finding.links,
                    remediation: finding.remediation.map {
                        BrewDoctorRemediation(
                            commands: $0.commands,
                            text: Self.stripANSIAndRedact($0.text)
                        )
                    }
                )
            }
            let isOK = jsonOutput.exitCode == 0 && sanitizedFindings.isEmpty
            report = BrewDoctorReport(
                ok: isOK,
                tier: parsed.tier,
                findings: sanitizedFindings,
                usedPlainTextFallback: false,
                updatedAt: now
            )
        } else {
            let plainOutput = try await runBrewCommand(arguments: ["doctor"], acceptedExitCodes: [0, 1])
            report = Self.parsePlainTextDoctorOutput(plainOutput, updatedAt: now)
        }

        let payloadJSON = try Self.encodeJSONString(report, source: "BrewDoctorReport")
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .brewDoctor,
                payloadJSON: payloadJSON,
                ok: report.ok,
                updatedAt: now
            )
        )
        await eventBus.publish(.diagnosticsUpdated(source: .brewDoctor, ok: report.ok, timestamp: now))
        return report
    }

    /// Returns the previously cached SWR `DiagnosticSnapshot` for `source`, if any.
    public func cachedDiagnosticSnapshot(for source: DiagnosticSource) throws(RackError) -> DiagnosticSnapshot? {
        try catalogStore.diagnosticSnapshot(for: source)
    }

}

import Foundation

extension BrewService {

    // MARK: - Phase 6 Symmetry: Uses, Batch Upgrades, Reinstall, Pin/Unpin & Maintenance

    /// Queries installed reverse dependents for a Formula (`brew uses --installed <formula>`).
    public func usesInstalled(formula: String) async throws(RackError) -> [String] {
        try Self.validatePackageTarget(formula, action: "uses")
        let output = try await runBrewCommand(arguments: ["uses", "--installed", formula])
        let cleaned = Self.stripANSIAndRedact(output.stdoutString)
        var seen: Set<String> = []
        var dependents: [String] = []
        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            dependents.append(trimmed)
        }
        return dependents.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Stage 1 batch upgrade preview (`brew upgrade --dry-run`) across all outdated Formulae & Casks.
    /// Automatically excludes the running `cmdrack` cask per ADR-5 Option 1.
    public func planUpgradeAll() async throws(RackError) -> BrewMutationPlan {
        let now = nowProvider()
        var elevationReasons: [String] = []
        if !writabilityChecker(paths.homebrewPrefixURL) {
            elevationReasons.append("brew_prefix_not_writable")
        }

        let outdatedCasks = (try? catalogStore.listInstalledWithCatalogMetadata(kind: .cask, outdatedOnly: true)) ?? []
        let dryRunOutput = try await runBrewCommand(arguments: ["upgrade", "--dry-run"])
        let rawDryRunText = Self.combineDryRunText(
            stdout: dryRunOutput.stdoutString,
            stderr: dryRunOutput.stderrString
        )
        let affected = Self.parseDryRunAffectedPackages(from: rawDryRunText, fallbackTarget: "all")

        let installedCmdRackFormula =
            (try? catalogStore.installedRecord(kind: .formula, token: Self.selfUpgradeCaskToken)) != nil
        let catalogFlagsCmdRackCask = outdatedCasks.contains { Self.isCmdRackCaskIdentifier($0.record.token) }
        let dryRunFlagsCmdRackCask = !installedCmdRackFormula && affected.contains { Self.isCmdRackCaskIdentifier($0) }
        let skipSelfUpgrade = catalogFlagsCmdRackCask || dryRunFlagsCmdRackCask

        let safeOutdatedCasks =
            skipSelfUpgrade
            ? outdatedCasks.filter { !Self.isCmdRackCaskIdentifier($0.record.token) }
            : outdatedCasks
        if safeOutdatedCasks.contains(where: { $0.record.hasPkgArtifact }) {
            elevationReasons.append("cask_pkg_artifact")
        }

        if skipSelfUpgrade {
            let safeTargets = affected.filter { !Self.isCmdRackCaskIdentifier($0) && $0 != "all" }
            let skipNote =
                "Skipped in-place self-upgrade for cask '\(Self.selfUpgradeCaskToken)' (ADR-5 Option 1). Quit CmdRack and run in Terminal:\n\(Self.selfUpgradeTerminalCommand)"
            let annotatedDryRun = rawDryRunText.isEmpty ? skipNote : "\(rawDryRunText)\n\n\(skipNote)"
            return BrewMutationPlan(
                action: .upgradeAll,
                kind: .formula,
                target: "all",
                arguments: safeTargets.isEmpty ? [] : ["upgrade"] + safeTargets,
                dryRunOutput: annotatedDryRun,
                affectedPackages: safeTargets,
                requiresElevation: !safeTargets.isEmpty && !elevationReasons.isEmpty,
                elevationReasons: safeTargets.isEmpty ? [] : elevationReasons,
                skippedSelfUpgradeCommand: Self.selfUpgradeTerminalCommand,
                plannedAt: now
            )
        }

        return BrewMutationPlan(
            action: .upgradeAll,
            kind: .formula,
            target: "all",
            arguments: ["upgrade"],
            dryRunOutput: rawDryRunText,
            affectedPackages: affected,
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            plannedAt: now
        )
    }

    /// Stage 1 targeted security upgrade preview (`brew upgrade --vulnerable --dry-run [--severity=<level>]`).
    public func planUpgradeVulnerable(minSeverity: String? = nil) async throws(RackError) -> BrewMutationPlan {
        let now = nowProvider()
        let allowedSeverities: Set<String> = ["low", "medium", "high", "critical"]
        let normalizedSeverity: String?
        if let rawSeverity = Self.nonEmptyTrimmed(minSeverity) {
            let lowered = rawSeverity.lowercased()
            guard allowedSeverities.contains(lowered) else {
                throw .commandFailed(
                    command: "brew upgrade --vulnerable",
                    exitCode: CLIExitCode.validationError.rawValue,
                    stderrSummary:
                        "Invalid vulnerability severity '\(CredentialRedactor.sanitizeUntrustedText(rawSeverity, maxLength: 32))'."
                )
            }
            normalizedSeverity = lowered
        } else {
            normalizedSeverity = nil
        }

        var elevationReasons: [String] = []
        if !writabilityChecker(paths.homebrewPrefixURL) {
            elevationReasons.append("brew_prefix_not_writable")
        }

        var baseArguments = ["upgrade", "--vulnerable"]
        var dryRunArguments = ["upgrade", "--vulnerable", "--dry-run"]
        if let normalizedSeverity {
            baseArguments.append("--severity=\(normalizedSeverity)")
            dryRunArguments.append("--severity=\(normalizedSeverity)")
        }

        let dryRunOutput = try await runBrewCommand(arguments: dryRunArguments)
        let combinedDryRun = Self.combineDryRunText(
            stdout: dryRunOutput.stdoutString,
            stderr: dryRunOutput.stderrString
        )
        let affected = Self.parseDryRunAffectedPackages(from: combinedDryRun, fallbackTarget: "vulnerable")

        return BrewMutationPlan(
            action: .upgradeVulnerable,
            kind: .formula,
            target: "vulnerable",
            arguments: baseArguments,
            dryRunOutput: combinedDryRun,
            affectedPackages: affected,
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            plannedAt: now
        )
    }

    /// Stage 1 reinstall plan (`brew reinstall [--formula|--cask] <target>`).
    ///
    /// Verified Homebrew 7.0.21 invariant: `brew reinstall` does NOT accept `--dry-run`;
    /// this method never passes `--dry-run` and instead synthesizes a non-mutating preview
    /// from package metadata.
    public func planReinstall(target: String, kind: PackageKind) async throws(RackError) -> BrewMutationPlan {
        try Self.validatePackageTarget(target, action: "reinstall")
        if Self.isSelfUpgradeTarget(action: .reinstall, kind: kind, target: target) {
            throw Self.makeSelfUpgradeBlockedError(action: .reinstall, target: target)
        }
        let now = nowProvider()

        var elevationReasons: [String] = []
        if !writabilityChecker(paths.homebrewPrefixURL) {
            elevationReasons.append("brew_prefix_not_writable")
        }
        if kind == .cask {
            let caskElevation = await detectCaskElevationReasons(token: target, action: .reinstall)
            for reason in caskElevation where !elevationReasons.contains(reason) {
                elevationReasons.append(reason)
            }
        }

        let arguments = ["reinstall", kind == .cask ? "--cask" : "--formula", target]
        let previewText = await buildReinstallPreview(kind: kind, target: target)

        return BrewMutationPlan(
            action: .reinstall,
            kind: kind,
            target: target,
            arguments: arguments,
            dryRunOutput: previewText,
            affectedPackages: [target],
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            plannedAt: now
        )
    }

    /// Pins a Formula or Cask (`brew pin [--formula|--cask] <target>`, supported for both on Homebrew 7.0.21),
    /// refreshes installed inventory, and reports refresh status separately from pin success.
    @discardableResult
    public func pin(target: String, kind: PackageKind) async throws(RackError) -> BrewPinResult {
        try await setPinState(target: target, kind: kind, pinned: true)
    }

    /// Unpins a Formula or Cask (`brew unpin [--formula|--cask] <target>`),
    /// refreshes installed inventory, and reports refresh status separately from unpin success.
    @discardableResult
    public func unpin(target: String, kind: PackageKind) async throws(RackError) -> BrewPinResult {
        try await setPinState(target: target, kind: kind, pinned: false)
    }

    internal func setPinState(
        target: String,
        kind: PackageKind,
        pinned: Bool
    ) async throws(RackError) -> BrewPinResult {
        let verb = pinned ? "pin" : "unpin"
        try Self.validatePackageTarget(target, action: verb)
        let arguments = [verb, kind == .cask ? "--cask" : "--formula", target]
        return try await engineCoordinator.runExclusive(
            engine: .brew,
            title: "brew \(verb) \(target)",
            target: target
        ) { _ throws(RackError) in
            _ = try await self.runBrewCommand(arguments: arguments)
            do throws(RackError) {
                _ = try await self.refreshInstalledInventory()
                return BrewPinResult(target: target, kind: kind, pinned: pinned)
            } catch {
                return BrewPinResult(
                    target: target,
                    kind: kind,
                    pinned: pinned,
                    inventoryRefreshSucceeded: false,
                    inventoryRefreshError: error
                )
            }
        }
    }

    /// Non-mutating maintenance preview (`brew cleanup -n [-s]` + `brew autoremove -n`).
    /// Safe default keeps `scrub = false` (never passes `-s` or `--prune=all` unless opted in).

}

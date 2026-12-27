import Foundation

extension BrewService {

    // MARK: - Two-Stage Mutations (Plan & Execute)

    /// Stage 1: evaluates `RuntimeGuardrail` for direct formula installations (returning a redirect
    /// recommendation unless `bypassRuntimeGuardrail == true`), pre-detects elevation needs from Cask
    /// `pkg`/`installer`/`uninstall.sudo` artifacts or non-writable `paths.homebrewPrefixURL`, and runs
    /// `brew <action> --dry-run [--cask] <target>`.
    ///
    /// Note: `.reinstall` routes directly to `planReinstall(target:kind:)` and never passes `--dry-run`.
    public func plan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool = false,
        adoptExistingApp: Bool = false
    ) async throws(RackError) -> BrewMutationPlan {
        switch action {
        case .reinstall:
            return try await planReinstall(target: target, kind: kind)
        case .upgradeAll:
            return try await planUpgradeAll()
        case .upgradeVulnerable:
            return try await planUpgradeVulnerable()
        case .install, .upgrade, .uninstall:
            break
        }
        try Self.validatePackageTarget(target, action: action.rawValue)
        let effectiveAdopt = adoptExistingApp && action == .install && kind == .cask
        let cmdrackCaskInstalled =
            (kind == .cask && action == .install && Self.isCmdRackCaskIdentifier(target))
            ? isCmdRackCaskInstalled()
            : false
        if Self.isSelfUpgradeTarget(
            action: action,
            kind: kind,
            target: target,
            adoptExistingApp: effectiveAdopt,
            isAlreadyInstalled: cmdrackCaskInstalled
        ) {
            throw Self.makeSelfUpgradeBlockedError(action: action, target: target)
        }

        let now = nowProvider()
        let baseArguments = Self.mutationArguments(
            action: action, kind: kind, target: target, dryRun: false, adoptExistingApp: effectiveAdopt
        )

        var guardrailClassification: OwnershipClassification?
        if kind == .formula && action == .install {
            let classification = try runtimeGuardrail.classify(formulaToken: target, isDirectUserRequest: true)
            guardrailClassification = classification
            if classification.shouldRedirectToVfox && !bypassRuntimeGuardrail {
                return BrewMutationPlan(
                    action: action,
                    kind: kind,
                    target: target,
                    arguments: baseArguments,
                    dryRunOutput: "",
                    affectedPackages: [],
                    requiresElevation: false,
                    elevationReasons: [],
                    guardrailClassification: classification,
                    guardrailBypassed: false,
                    plannedAt: now
                )
            }
        }

        var elevationReasons: [String] = []
        if !writabilityChecker(paths.homebrewPrefixURL) {
            elevationReasons.append("brew_prefix_not_writable")
        }

        if kind == .cask {
            let caskElevation = await detectCaskElevationReasons(token: target, action: action)
            for reason in caskElevation where !elevationReasons.contains(reason) {
                elevationReasons.append(reason)
            }
        }

        let dryRunArguments = Self.mutationArguments(
            action: action, kind: kind, target: target, dryRun: true, adoptExistingApp: effectiveAdopt
        )
        let combinedDryRun: String
        let affectedPackages: [String]
        do throws(RackError) {
            let dryRunOutput = try await runBrewCommand(arguments: dryRunArguments)
            combinedDryRun = Self.combineDryRunText(
                stdout: dryRunOutput.stdoutString, stderr: dryRunOutput.stderrString)
            affectedPackages = Self.parseDryRunAffectedPackages(from: combinedDryRun, fallbackTarget: target)
        } catch {
            guard action == .uninstall, Self.isUnsupportedDryRunOptionError(error) else {
                throw error
            }
            combinedDryRun = await buildFallbackUninstallPreview(kind: kind, target: target)
            affectedPackages = [target]
        }

        return BrewMutationPlan(
            action: action,
            kind: kind,
            target: target,
            arguments: baseArguments,
            dryRunOutput: combinedDryRun,
            affectedPackages: affectedPackages,
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            guardrailClassification: guardrailClassification,
            guardrailBypassed: guardrailClassification?.shouldRedirectToVfox == true && bypassRuntimeGuardrail,
            adoptExistingApp: effectiveAdopt,
            plannedAt: now
        )
    }

    internal static func isUnsupportedDryRunOptionError(_ error: RackError) -> Bool {
        guard case let .commandFailed(_, _, stderrSummary) = error else {
            return false
        }
        let lowered = stderrSummary.lowercased()
        let mentionsDryRun = lowered.contains("--dry-run") || lowered.contains("option: -n")
        let indicatesInvalidOption =
            lowered.contains("invalid option")
            || lowered.contains("unknown option")
            || lowered.contains("unrecognized option")
        return mentionsDryRun && indicatesInvalidOption
    }

    internal func buildFallbackUninstallPreview(kind: PackageKind, target: String) async -> String {
        var lines: [String] = [
            "Note: This Homebrew version does not support `brew uninstall --dry-run`.",
            "Non-mutating preview synthesized from package metadata (no changes have been made):",
            "Target: \(kind.rawValue) \(target)",
        ]
        await appendMetadataPreviewLines(to: &lines, kind: kind, target: target)
        return lines.joined(separator: "\n")
    }

    @discardableResult
    public func execute(
        plan: BrewMutationPlan,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> BrewMutationExecutionResult {
        let hasAdoptArg = plan.adoptExistingApp || plan.arguments.contains("--adopt")
        let cmdrackCaskInstalled =
            (plan.kind == .cask && plan.action == .install && Self.isCmdRackCaskIdentifier(plan.target))
            ? isCmdRackCaskInstalled()
            : false
        if Self.isSelfUpgradeTarget(
            action: plan.action,
            kind: plan.kind,
            target: plan.target,
            adoptExistingApp: hasAdoptArg,
            isAlreadyInstalled: cmdrackCaskInstalled
        ) {
            throw Self.makeSelfUpgradeBlockedError(action: plan.action, target: plan.target)
        }
        if Self.isBareUpgradeArguments(plan.arguments) && isCmdRackCaskOutdated() {
            throw Self.makeSelfUpgradeBlockedError(action: .upgrade, target: Self.selfUpgradeCaskToken)
        }
        if plan.action == .upgradeAll,
            plan.arguments.dropFirst().contains(where: { Self.isCmdRackCaskIdentifier($0) }),
            (try? catalogStore.installedRecord(kind: .formula, token: Self.selfUpgradeCaskToken)) == nil
        {
            throw Self.makeSelfUpgradeBlockedError(action: .upgrade, target: Self.selfUpgradeCaskToken)
        }
        let isUninstallCommand =
            plan.action == .uninstall
            || (plan.arguments.first.map { Self.uninstallCommandAliases.contains($0) } ?? false)
        if isUninstallCommand,
            plan.arguments.contains("--yes") || plan.arguments.contains("-y")
        {
            throw .commandFailed(
                command: "brew \(plan.arguments.joined(separator: " "))",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary: "brew uninstall does not accept --yes/-y."
            )
        }
        if plan.action == .upgradeAll && plan.arguments.isEmpty {
            return BrewMutationExecutionResult(
                plan: plan,
                exitCode: 0,
                usedInteractiveRunner: false,
                wasCancelled: false,
                durationMS: 0,
                caskInventoryEvent: nil,
                refreshedInventoryCount: 0,
                inventoryRefreshSucceeded: true,
                inventoryRefreshError: nil
            )
        }
        if plan.shouldRedirectToVfox {
            let suggested = plan.guardrailClassification?.vfoxPlugin ?? "vfox"
            throw .commandFailed(
                command: "brew \(plan.arguments.joined(separator: " "))",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Blocked by runtime guardrail: install via vfox plugin '\(suggested)' or bypass explicitly."
            )
        }

        if plan.requiresElevation && interactiveRunner == nil {
            throw .sudoRequired(package: plan.target)
        }

        let taskTitle: String
        switch plan.action {
        case .upgradeAll:
            taskTitle = "brew upgrade"
        case .upgradeVulnerable:
            taskTitle = "brew \(plan.arguments.joined(separator: " "))"
        case .install, .upgrade, .uninstall, .reinstall:
            taskTitle = "brew \(plan.action.rawValue) \(plan.target)"
        }
        let tracksCasks = plan.kind == .cask || plan.action == .upgradeAll
        return try await engineCoordinator.runExclusive(
            engine: .brew,
            title: taskTitle,
            target: plan.target,
            requiresElevation: plan.requiresElevation
        ) { _ throws(RackError) in
            var env = Self.enforcedEnvironmentAdditions(for: plan.arguments, base: try self.runtimeProxyEnvironment())
            env["HOMEBREW_NO_ASK"] = "1"

            let preCasks: [String: String] =
                if tracksCasks {
                    Dictionary(
                        uniqueKeysWithValues: (try? self.catalogStore.listInstalledInventory(kind: .cask))?
                            .map { ($0.token, $0.installedVersion) } ?? []
                    )
                } else {
                    [:]
                }

            let exitCode: Int32
            let usedInteractiveRunner: Bool
            let wasCancelled: Bool
            let durationMS: Int

            if let interactiveRunner {
                usedInteractiveRunner = true
                let spec = try self.makeInteractiveBrewCommandSpec(
                    taskTitle: taskTitle,
                    arguments: plan.arguments,
                    baseEnvironment: env,
                    requiresElevationHint: plan.requiresElevation
                )
                let result = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                exitCode = result.exitCode
                wasCancelled = result.wasCancelled
                durationMS = result.durationMS
                if !wasCancelled && exitCode != 0 {
                    _ = await self.reconcileInventoryAfterMutation(tracksCasks: tracksCasks, preCasks: preCasks)
                    throw .commandFailed(
                        command: "brew \(plan.arguments.joined(separator: " "))",
                        exitCode: exitCode,
                        stderrSummary: "Interactive Homebrew task exited with status \(exitCode)."
                    )
                }
            } else {
                usedInteractiveRunner = false
                wasCancelled = false
                do throws(RackError) {
                    let output = try await self.runBrewCommand(
                        arguments: plan.arguments,
                        extraEnvironment: env,
                        timeout: Self.mutationCommandTimeout
                    )
                    exitCode = output.exitCode
                    durationMS = output.durationMS
                } catch {
                    _ = await self.reconcileInventoryAfterMutation(tracksCasks: tracksCasks, preCasks: preCasks)
                    throw error
                }
            }

            if wasCancelled {
                let reconciled = await self.reconcileInventoryAfterMutation(
                    tracksCasks: tracksCasks,
                    preCasks: preCasks
                )
                return BrewMutationExecutionResult(
                    plan: plan,
                    exitCode: exitCode,
                    usedInteractiveRunner: usedInteractiveRunner,
                    wasCancelled: true,
                    durationMS: durationMS,
                    caskInventoryEvent: reconciled.caskEvent,
                    refreshedInventoryCount: reconciled.refreshedCount,
                    inventoryRefreshSucceeded: reconciled.succeeded,
                    inventoryRefreshError: reconciled.error
                )
            }

            let reconciled = await self.reconcileInventoryAfterMutation(tracksCasks: tracksCasks, preCasks: preCasks)

            return BrewMutationExecutionResult(
                plan: plan,
                exitCode: exitCode,
                usedInteractiveRunner: usedInteractiveRunner,
                wasCancelled: false,
                durationMS: durationMS,
                caskInventoryEvent: reconciled.caskEvent,
                refreshedInventoryCount: reconciled.refreshedCount,
                inventoryRefreshSucceeded: reconciled.succeeded,
                inventoryRefreshError: reconciled.error
            )
        }
    }

    internal func reconcileInventoryAfterMutation(
        tracksCasks: Bool,
        preCasks: [String: String]
    ) async -> (refreshedCount: Int, succeeded: Bool, error: RackError?, caskEvent: CaskInventoryChanged?) {
        do throws(RackError) {
            let refreshed = try await self.refreshInstalledInventory()
            var caskEvent: CaskInventoryChanged?
            if tracksCasks {
                let postCasks = Dictionary(
                    uniqueKeysWithValues:
                        refreshed
                        .filter { $0.kind == .cask }
                        .map { ($0.token, $0.installedVersion) }
                )
                let computed = Self.buildCaskInventoryEvent(
                    before: preCasks,
                    after: postCasks,
                    timestamp: self.nowProvider()
                )
                if !computed.installedTokens.isEmpty
                    || !computed.uninstalledTokens.isEmpty
                    || !computed.upgradedTokens.isEmpty
                {
                    caskEvent = computed
                    await self.eventBus.publish(.caskInventoryChanged(computed))
                }
            }
            return (refreshed.count, true, nil, caskEvent)
        } catch {
            return (0, false, error, nil)
        }
    }

}

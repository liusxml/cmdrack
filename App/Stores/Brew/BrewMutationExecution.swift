import Foundation
import Observation
import RackCore

extension BrewStore {
    func executePresentedPlan() {
        guard let appState, let presented = presentedPlan, !isExecutingMutation else { return }
        let plan = presented.plan

        if plan.shouldRedirectToVfox {
            return
        }

        if plan.arguments.isEmpty, let skippedCommand = plan.skippedSelfUpgradeCommand {
            presentedPlan = nil
            appState.presentSelfUpgradeGuard(command: skippedCommand)
            return
        }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Execute Homebrew Mutation"
            )
            return
        }

        // Dismiss modal confirmation sheet immediately BEFORE starting interactive PTY execution
        // so elevated sudo / Touch ID prompts in TerminalDrawerView are never blocked by a modal sheet.
        presentedPlan = nil

        if plan.requiresElevation {
            appState.expandAndFocusTerminalDrawer()
        }

        if appState.isUITestMode || appState.isPreviewMode {
            return
        }

        isExecutingMutation = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isExecutingMutation = false }

            do throws(RackError) {
                let result = try await appState.brewService.execute(
                    plan: plan,
                    interactiveRunner: appState.terminalRunner
                )
                if !result.wasCancelled && !result.inventoryRefreshSucceeded {
                    self.presentInventoryRefreshWarning(
                        targetName: plan.target,
                        error: result.inventoryRefreshError,
                        using: appState
                    )
                }
                self.refreshAfterMutation()
            } catch {
                self.refreshAfterMutation()
                if BrewService.isSelfUpgradeBlockedError(error) {
                    appState.presentSelfUpgradeGuard(command: BrewService.selfUpgradeTerminalCommand)
                    return
                }
                appState.errorCenter.present(error, context: "Execute Homebrew Mutation")
            }
        }
    }

    internal func refreshAfterMutation() {
        refreshMetadataCounts()
        executeSearchImmediately()
        if let current = selectedResult {
            loadDetail(for: current)
        }
    }

    internal func presentInventoryRefreshWarning(
        targetName: String,
        error: RackError?,
        using appState: AppShellState
    ) {
        let detail =
            error?.localizedDescription()
            ?? String(
                localized: "brew.mutation.inventory_refresh_fallback_detail",
                defaultValue: "Unable to read updated Homebrew inventory.",
                table: "CoreViews"
            )
        let warningMessage = String(
            localized: "brew.mutation.inventory_refresh_warning",
            defaultValue:
                "Homebrew action succeeded for \(targetName), but refreshing local inventory failed (\(detail)). Retry to refresh inventory only.",
            table: "CoreViews"
        )
        appState.errorCenter.present(
            .databaseError(detail: warningMessage),
            context: "Refresh Homebrew Inventory",
            retryAction: { [weak self] in
                await self?.retryInventoryRefreshOnly()
            }
        )
    }

    internal func retryInventoryRefreshOnly() async {
        guard let appState else { return }
        if appState.hasActiveWriteTask {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Refresh Homebrew Inventory",
                retryAction: { [weak self] in
                    await self?.retryInventoryRefreshOnly()
                }
            )
            return
        }
        do {
            _ = try await appState.brewService.refreshInstalledInventory()
            refreshMetadataCounts()
            executeSearchImmediately()
            if let current = selectedResult {
                loadDetail(for: current)
            }
        } catch {
            appState.errorCenter.present(
                error,
                context: "Refresh Homebrew Inventory",
                retryAction: { [weak self] in
                    await self?.retryInventoryRefreshOnly()
                }
            )
        }
    }

    /// Builds the primary non-destructive CLI command matching the package's current state:
    /// `brew install` for uninstalled packages, `brew upgrade` for outdated packages, and
    /// `brew info` for installed up-to-date packages (never silently copying `brew uninstall`).
    func primaryCLICommand(for result: BrewSearchResult) -> String {
        if !result.isInstalled {
            return cliCommand(for: result, action: .install)
        }
        if result.outdated {
            return cliCommand(for: result, action: .upgrade)
        }
        var parts = ["brew", "info"]
        if result.record.kind == .cask {
            parts.append("--cask")
        }
        parts.append(result.record.token)
        return parts.joined(separator: " ")
    }

    func cliCommand(for result: BrewSearchResult, action: BrewMutationAction) -> String {
        switch action {
        case .upgradeAll:
            return "brew upgrade"
        case .upgradeVulnerable:
            return "brew upgrade --vulnerable"
        case .reinstall:
            let kindFlag = result.record.kind == .cask ? "--cask" : "--formula"
            return "brew reinstall \(kindFlag) \(result.record.token)"
        case .install, .upgrade, .uninstall:
            var parts = ["brew", action.rawValue]
            if result.record.kind == .cask {
                parts.append("--cask")
            }
            parts.append(result.record.token)
            return parts.joined(separator: " ")
        }
    }

    func copyPrimaryCLICommand(for result: BrewSearchResult) {
        RackPasteboard.copy(primaryCLICommand(for: result))
    }

    func copyCLICommand(for result: BrewSearchResult, action: BrewMutationAction) {
        RackPasteboard.copy(cliCommand(for: result, action: action))
    }

    func copyPackageName(_ result: BrewSearchResult) {
        RackPasteboard.copy(result.record.token)
    }

    // MARK: - Private Helpers

    internal func refreshMetadataCounts() {
        guard let appState else { return }
        catalogFormulaCount = (try? appState.catalogStore.catalogCount(kind: .formula)) ?? 0
        catalogCaskCount = (try? appState.catalogStore.catalogCount(kind: .cask)) ?? 0
        totalCatalogCount = catalogFormulaCount + catalogCaskCount
        let installed = (try? appState.catalogStore.listInstalledInventory()) ?? []
        installedCount = installed.count
        outdatedCount = installed.filter(\.outdated).count
        appState.updateSidebarBadges(outdatedBrewCount: outdatedCount)

        let formulaSync = try? appState.catalogStore.syncState(for: .brewFormula)?.lastOKAt
        let caskSync = try? appState.catalogStore.syncState(for: .brewCask)?.lastOKAt
        lastCatalogSyncAt = [formulaSync, caskSync].compactMap { $0 }.max()
    }

    internal func buildOfflineDryRunPlan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool,
        appState: AppShellState
    ) -> BrewMutationPlan {
        switch action {
        case .upgradeAll:
            return BrewMutationPlan(
                action: .upgradeAll,
                kind: .formula,
                target: "all",
                arguments: ["upgrade"],
                dryRunOutput: "Would upgrade all outdated Homebrew Formulae and Casks.",
                affectedPackages: ["jq"],
                requiresElevation: false,
                elevationReasons: []
            )
        case .upgradeVulnerable:
            return BrewMutationPlan(
                action: .upgradeVulnerable,
                kind: .formula,
                target: "vulnerable",
                arguments: ["upgrade", "--vulnerable", "--severity=high"],
                dryRunOutput: "Would upgrade vulnerable Formulae with available security fixes.",
                affectedPackages: ["openssl@3"],
                requiresElevation: false,
                elevationReasons: []
            )
        case .reinstall:
            let record = try? appState.catalogStore.catalogRecord(kind: kind, token: target)
            let hasPkg = record?.hasPkgArtifact ?? false
            let elevationReasons = hasPkg ? ["cask_pkg_artifact"] : []
            let kindFlag = kind == .cask ? "--cask" : "--formula"
            return BrewMutationPlan(
                action: .reinstall,
                kind: kind,
                target: target,
                arguments: ["reinstall", kindFlag, target],
                dryRunOutput:
                    "Note: `brew reinstall` does not provide a `--dry-run` mode.\nCommand: brew reinstall \(kindFlag) \(target)",
                affectedPackages: [target],
                requiresElevation: !elevationReasons.isEmpty,
                elevationReasons: elevationReasons
            )
        case .install, .upgrade, .uninstall:
            break
        }

        var args = [action.rawValue]
        if kind == .cask {
            args.append("--cask")
        }
        args.append(target)

        var classification: OwnershipClassification?
        if kind == .formula && action == .install {
            classification = try? appState.runtimeGuardrail.classify(formulaToken: target, isDirectUserRequest: true)
            if classification?.shouldRedirectToVfox == true && !bypassRuntimeGuardrail {
                return BrewMutationPlan(
                    action: action,
                    kind: kind,
                    target: target,
                    arguments: args,
                    dryRunOutput: "",
                    affectedPackages: [],
                    requiresElevation: false,
                    elevationReasons: [],
                    guardrailClassification: classification,
                    guardrailBypassed: false
                )
            }
        }

        let record = try? appState.catalogStore.catalogRecord(kind: kind, token: target)
        let hasPkg = record?.hasPkgArtifact ?? false
        let elevationReasons = hasPkg ? ["cask_pkg_artifact"] : []
        let dryRunText = "Would \(action.rawValue) \(kind.rawValue) \(target)"

        return BrewMutationPlan(
            action: action,
            kind: kind,
            target: target,
            arguments: args,
            dryRunOutput: dryRunText,
            affectedPackages: [target],
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            guardrailClassification: classification,
            guardrailBypassed: classification?.shouldRedirectToVfox == true && bypassRuntimeGuardrail
        )
    }

    internal func subscribeToEventBus(appState: AppShellState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .brew
                switch event {
                case .brewInventoryChanged, .caskInventoryChanged:
                    if isActive {
                        self.refreshMetadataCounts()
                        self.executeSearchImmediately()
                        if let current = self.selectedResult {
                            self.loadDetail(for: current)
                        }
                    } else {
                        self.needsRefresh = true
                    }
                case .catalogUpdated:
                    if isActive {
                        self.refreshMetadataCounts()
                        self.executeSearchImmediately()
                    } else {
                        self.needsRefresh = true
                    }
                case .preferencesChanged:
                    if isActive {
                        self.loadBrewEnvSettings()
                    } else {
                        self.needsRefresh = true
                    }
                case .vfoxInventoryChanged, .diagnosticsUpdated, .proxyConfigChanged,
                    .shellConfigChanged, .activeTaskChanged, .networkStatusChanged:
                    break
                }
            }
        }
    }
}

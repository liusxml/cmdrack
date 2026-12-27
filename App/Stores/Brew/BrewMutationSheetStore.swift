import Foundation
import Observation
import RackCore

extension BrewStore {
    // MARK: - Catalog Sync

    func syncCatalog(force: Bool = true) async {
        guard let appState, !isSyncingCatalog else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            lastCatalogSyncAt = Date()
            syncStatusMessage = String(
                localized: "brew.sync.offline_ready",
                defaultValue: "Local fixture catalog ready.",
                table: "CoreViews"
            )
            return
        }

        isSyncingCatalog = true
        syncStatusMessage = nil
        recoverableErrorMessage = nil
        defer { isSyncingCatalog = false }

        do {
            let report = try await appState.brewService.syncCatalog(force: force)
            rateLimitRetryAfterSeconds = nil
            rateLimitResetDate = nil
            refreshMetadataCounts()
            executeSearchImmediately()
            let total = report.formula.recordCount + report.cask.recordCount
            syncStatusMessage = String(
                localized: "brew.sync.completed",
                defaultValue: "Synced \(total) Homebrew packages in \(report.durationMS) ms.",
                table: "CoreViews"
            )

            if !appState.hasActiveWriteTask {
                do {
                    _ = try await appState.brewService.refreshInstalledInventory()
                    refreshMetadataCounts()
                    executeSearchImmediately()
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
        } catch {
            if case let .rateLimited(_, retryAfter) = error {
                let seconds = retryAfter ?? 60
                rateLimitRetryAfterSeconds = seconds
                rateLimitResetDate = Date().addingTimeInterval(TimeInterval(seconds))
            }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync Homebrew Catalog",
                retryAction: { [weak self] in
                    await self?.syncCatalog(force: force)
                }
            )
        }
    }

    // MARK: - Two-Stage Mutation Plan (--dry-run) & Execution

    func preparePlan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool = false,
        adoptExistingApp: Bool = false,
        expectedPresentationID: UUID? = nil
    ) async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: action,
                kind: kind,
                target: target,
                bypassRuntimeGuardrail: bypassRuntimeGuardrail,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.plan(
                action: action,
                kind: kind,
                target: target,
                bypassRuntimeGuardrail: bypassRuntimeGuardrail,
                adoptExistingApp: adoptExistingApp
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            if BrewService.isSelfUpgradeBlockedError(error) {
                appState.presentSelfUpgradeGuard(command: BrewService.selfUpgradeTerminalCommand)
                return
            }
            appState.errorCenter.present(
                error,
                context: "Homebrew --dry-run Preview",
                retryAction: { [weak self] in
                    await self?.preparePlan(
                        action: action,
                        kind: kind,
                        target: target,
                        bypassRuntimeGuardrail: bypassRuntimeGuardrail,
                        adoptExistingApp: adoptExistingApp,
                        expectedPresentationID: expectedPresentationID
                    )
                }
            )
        }
    }

    func prepareUpgradeAllPlan() async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: .upgradeAll,
                kind: .formula,
                target: "all",
                bypassRuntimeGuardrail: false,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.planUpgradeAll()
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            appState.errorCenter.present(
                error,
                context: "Homebrew Upgrade All Preview",
                retryAction: { [weak self] in
                    await self?.prepareUpgradeAllPlan()
                }
            )
        }
    }

    func prepareUpgradeVulnerablePlan(minSeverity: String? = "high") async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: .upgradeVulnerable,
                kind: .formula,
                target: "vulnerable",
                bypassRuntimeGuardrail: false,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.planUpgradeVulnerable(minSeverity: minSeverity)
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            appState.errorCenter.present(
                error,
                context: "Homebrew Security Upgrade Preview",
                retryAction: { [weak self] in
                    await self?.prepareUpgradeVulnerablePlan(minSeverity: minSeverity)
                }
            )
        }
    }

    var hasValidMaintenancePreview: Bool {
        guard let preview = maintenancePreview,
            maintenanceErrorMessage == nil,
            !isLoadingMaintenancePreview
        else {
            return false
        }
        return !maintenanceRunCleanup || preview.scrubEnabled == maintenanceScrubCache
    }

    func togglePin(kind: PackageKind, target: String, currentlyPinned: Bool) async {
        guard let appState, !isPinningPackage, !isExecutingMutation else { return }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: currentlyPinned ? "Unpin Homebrew Package" : "Pin Homebrew Package"
            )
            return
        }

        isPinningPackage = true
        syncStatusMessage = nil
        defer { isPinningPackage = false }

        if appState.isUITestMode || appState.isPreviewMode {
            syncStatusMessage =
                currentlyPinned
                ? String(
                    localized: "brew.pin.unpinned_status",
                    defaultValue: "Unpinned '\(target)'.",
                    table: "CoreViews"
                )
                : String(
                    localized: "brew.pin.pinned_status",
                    defaultValue: "Pinned '\(target)'. It will be skipped by brew upgrade.",
                    table: "CoreViews"
                )
            return
        }

        do {
            let pinResult: BrewPinResult
            if currentlyPinned {
                pinResult = try await appState.brewService.unpin(target: target, kind: kind)
                syncStatusMessage = String(
                    localized: "brew.pin.unpinned_status",
                    defaultValue: "Unpinned '\(target)'.",
                    table: "CoreViews"
                )
            } else {
                pinResult = try await appState.brewService.pin(target: target, kind: kind)
                syncStatusMessage = String(
                    localized: "brew.pin.pinned_status",
                    defaultValue: "Pinned '\(target)'. It will be skipped by brew upgrade.",
                    table: "CoreViews"
                )
            }
            if !pinResult.inventoryRefreshSucceeded {
                presentInventoryRefreshWarning(
                    targetName: target,
                    error: pinResult.inventoryRefreshError,
                    using: appState
                )
            }
            refreshMetadataCounts()
            executeSearchImmediately()
            if let current = selectedResult {
                loadDetail(for: current)
            }
        } catch {
            appState.errorCenter.present(
                error,
                context: currentlyPinned ? "Unpin Homebrew Package" : "Pin Homebrew Package"
            )
        }
    }

}

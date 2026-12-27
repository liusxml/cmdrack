import AppKit
import Foundation
import RackCore

extension AppShellState {
    // MARK: - Sidebar Badges

    func refreshSidebarBadges() {
        var next = sidebarBadges

        if let installed = try? catalogStore.listInstalledInventory() {
            next.outdatedBrewCount = installed.filter(\.outdated).count
        }

        let decoder = ActionPlan.makeJSONDecoder()
        var cachedDiagnosticWarning = false
        if let vulnsSnap = try? catalogStore.diagnosticSnapshot(for: .brewVulns),
            let report = try? decoder.decode(BrewVulnsReport.self, from: Data(vulnsSnap.payloadJSON.utf8)),
            !report.complete || report.highSeverityFixableCount > 0
        {
            cachedDiagnosticWarning = true
        }
        if !cachedDiagnosticWarning,
            let brewDocSnap = try? catalogStore.diagnosticSnapshot(for: .brewDoctor),
            let report = try? decoder.decode(BrewDoctorReport.self, from: Data(brewDocSnap.payloadJSON.utf8)),
            !report.ok
        {
            cachedDiagnosticWarning = true
        }
        if !cachedDiagnosticWarning,
            let vfoxDocSnap = try? catalogStore.diagnosticSnapshot(for: .vfoxDoctor),
            let report = try? decoder.decode(VfoxDoctorReport.self, from: Data(vfoxDocSnap.payloadJSON.utf8)),
            !report.ok
        {
            cachedDiagnosticWarning = true
        }
        if !isOnline {
            cachedDiagnosticWarning = true
        }
        next.hasOverviewWarning = cachedDiagnosticWarning || workspaceStores.loadedOverviewHasWarning
        sidebarBadges = next
    }

    func updateSidebarBadges(
        outdatedBrewCount: Int? = nil,
        hasOverviewWarning: Bool? = nil,
        hasPendingShellSync: Bool? = nil,
        hasMCPAttention: Bool? = nil
    ) {
        var next = sidebarBadges
        if let outdatedBrewCount { next.outdatedBrewCount = outdatedBrewCount }
        if let hasOverviewWarning { next.hasOverviewWarning = hasOverviewWarning }
        if let hasPendingShellSync { next.hasPendingShellSync = hasPendingShellSync }
        if let hasMCPAttention { next.hasMCPAttention = hasMCPAttention }
        sidebarBadges = next
    }

    // MARK: - Deep Link Routing & Plan Execution

    func handleIncomingURL(_ url: URL) {
        guard url.scheme == RackCoreInfo.urlScheme, url.host == "review-plan" else { return }
        let rawCandidate = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let correlationID = UUID()

        do {
            let consumedPlan = try planStore.consume(planID: rawCandidate)
            lastDeepLinkError = nil
            let presented = PresentedActionPlan(plan: consumedPlan)
            if pendingPlanReview == nil && !isWorkflowRunning {
                pendingPlanReview = presented
            } else {
                queuedPlanReviews.append(presented)
            }
            diagnosticsLogger.withCorrelationID(correlationID, category: "deep-link")
                .info(
                    "Consumed single-use ActionPlan \(consumedPlan.planID.uuidString.lowercased()) (\(consumedPlan.operations.count) ops)."
                )
        } catch {
            lastDeepLinkError = error.localizedDescription()
            errorCenter.present(error, context: "Deep Link Plan Review", correlationID: correlationID)
        }
    }

    func dismissPlanReview(id: UUID) {
        if pendingPlanReview?.id == id { pendingPlanReview = nil }
        promoteNextQueuedPlanIfIdle()
    }

    func executeApprovedPlan(
        _ presentedPlan: PresentedActionPlan,
        approvedOperations: [ApprovedPlanOperation]
    ) {
        guard !isWorkflowRunning, !isCleaningManagedData, !isOnboardingMutating else {
            let busyTask = activeTask?.title ?? activePlanExecution?.currentStepDescription ?? "Active task"
            errorCenter.present(
                .engineBusy(engine: "cmdrack", activeTask: busyTask),
                context: "Execute Reviewed ActionPlan"
            )
            return
        }

        if pendingPlanReview?.id == presentedPlan.id { pendingPlanReview = nil }
        expandAndFocusTerminalDrawer()

        let unfinishedOperations = approvedOperations.filter {
            !presentedPlan.completedOperationIndices.contains($0.index)
        }
        guard !unfinishedOperations.isEmpty else {
            promoteNextQueuedPlanIfIdle()
            return
        }

        isWorkflowRunning = true
        let totalOps = presentedPlan.plan.operations.count
        activeWorkflowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var completedIndices = presentedPlan.completedOperationIndices
            var inventoryRefreshFailures: [(target: String, error: RackError?)] = []
            var wasCancelled = false
            var shouldPromoteNext = false

            defer {
                self.activeWorkflowTask = nil
                self.activePlanExecution = nil
                self.isWorkflowRunning = false
                if shouldPromoteNext {
                    self.promoteNextQueuedPlanIfIdle()
                }
            }

            do {
                try self.actionPlanWorkflowUseCase.validate(presentedPlan.plan)
                for item in unfinishedOperations {
                    if Task.isCancelled {
                        wasCancelled = true
                        break
                    }

                    let stepDescription = String(
                        localized: "plan.review.executing_item",
                        defaultValue:
                            "Executing \(item.operation.engine.rawValue) \(item.operation.action.rawValue) \(item.operation.target)…"
                    )
                    self.activePlanExecution = ActivePlanExecutionStatus(
                        planID: presentedPlan.id,
                        completedCount: completedIndices.count,
                        totalCount: totalOps,
                        currentStepDescription: stepDescription
                    )

                    switch item.operation.engine {
                    case .brew:
                        guard let brewPlan = item.brewPlan else { continue }
                        let result = try await self.brewService.execute(
                            plan: brewPlan,
                            interactiveRunner: self.terminalRunner
                        )
                        if result.wasCancelled {
                            wasCancelled = true
                            break
                        }
                        completedIndices.insert(item.index)
                        if !result.inventoryRefreshSucceeded {
                            inventoryRefreshFailures.append((item.operation.target, result.inventoryRefreshError))
                        }

                    case .vfox:
                        let version = item.operation.version ?? "latest"
                        switch item.operation.action {
                        case .install, .upgrade:
                            let result = try await self.vfoxService.installVersion(
                                plugin: item.operation.target,
                                version: version,
                                setGlobalIfFirst: true,
                                interactiveRunner: self.terminalRunner
                            )
                            if result.wasCancelled {
                                wasCancelled = true
                                break
                            }
                            completedIndices.insert(item.index)
                        case .switchSDK:
                            if let projectPath = item.operation.projectPath {
                                try await self.vfoxService.useProjectVersion(
                                    plugin: item.operation.target,
                                    version: version,
                                    projectDirectory: URL(fileURLWithPath: projectPath, isDirectory: true)
                                )
                            } else {
                                try await self.vfoxService.useGlobalVersion(
                                    plugin: item.operation.target,
                                    version: version
                                )
                            }
                            completedIndices.insert(item.index)
                        case .uninstall:
                            guard
                                let concreteVersion = item.operation.version?.trimmingCharacters(
                                    in: .whitespacesAndNewlines),
                                !concreteVersion.isEmpty,
                                concreteVersion.lowercased() != "latest"
                            else {
                                throw RackError.commandFailed(
                                    command: "vfox uninstall \(item.operation.target)",
                                    exitCode: CLIExitCode.validationError.rawValue,
                                    stderrSummary:
                                        "vfox uninstall requires an explicit concrete version (cannot be omitted or 'latest')."
                                )
                            }
                            try await self.vfoxService.uninstallVersion(
                                plugin: item.operation.target,
                                version: concreteVersion
                            )
                            completedIndices.insert(item.index)
                        }
                    }

                    if wasCancelled { break }
                }

                if !inventoryRefreshFailures.isEmpty {
                    let targets = inventoryRefreshFailures.map(\.target).joined(separator: ", ")
                    let detail =
                        inventoryRefreshFailures.first?.error?.localizedDescription()
                        ?? String(
                            localized: "plan.review.inventory_refresh_fallback_detail",
                            defaultValue: "Unable to read updated Homebrew inventory."
                        )
                    let warningMessage = String(
                        localized: "plan.review.inventory_refresh_warning",
                        defaultValue:
                            "Package changes succeeded for \(targets), but refreshing the local Homebrew inventory failed (\(detail)). Retry to refresh inventory only without re-running installation."
                    )
                    self.errorCenter.present(
                        .databaseError(detail: warningMessage),
                        context: "Refresh Homebrew Inventory After ActionPlan",
                        retryAction: { [weak self] in
                            await self?.retryBrewInventoryRefreshOnly()
                        }
                    )
                }

                shouldPromoteNext = true
            } catch {
                if Task.isCancelled {
                    shouldPromoteNext = true
                    return
                }
                if let rackError = error as? RackError, BrewService.isSelfUpgradeBlockedError(rackError) {
                    self.presentSelfUpgradeGuard(command: BrewService.selfUpgradeTerminalCommand)
                    shouldPromoteNext = true
                    return
                }
                let retryPlan = PresentedActionPlan(
                    plan: presentedPlan.plan,
                    completedOperationIndices: completedIndices
                )
                self.errorCenter.present(
                    error: error,
                    context: "Execute Reviewed ActionPlan",
                    retryAction: { [weak self] in
                        self?.presentPlanForRetry(retryPlan)
                    }
                )
            }
        }
    }

    func handlePlanSheetDismissed() { promoteNextQueuedPlanIfIdle() }

    func presentSelfUpgradeGuard(command: String = BrewService.selfUpgradeTerminalCommand) {
        pendingSelfUpgradeCommand = command
        isSelfUpgradeAlertPresented = true
    }

    func copySelfUpgradeCommand(andQuit: Bool) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(pendingSelfUpgradeCommand, forType: .string)
        isSelfUpgradeAlertPresented = false
        if andQuit { NSApplication.shared.terminate(nil) }
    }

    private func presentPlanForRetry(_ plan: PresentedActionPlan) {
        if let current = pendingPlanReview, current.id != plan.id {
            queuedPlanReviews.insert(current, at: 0)
        }
        pendingPlanReview = plan
    }

    private func promoteNextQueuedPlanIfIdle() {
        guard pendingPlanReview == nil, !isWorkflowRunning, !queuedPlanReviews.isEmpty else { return }
        pendingPlanReview = queuedPlanReviews.removeFirst()
    }

    private func retryBrewInventoryRefreshOnly() async {
        do {
            _ = try await brewService.refreshInstalledInventory()
            foregroundRefreshToken &+= 1
        } catch {
            errorCenter.present(
                error,
                context: "Refresh Homebrew Inventory",
                retryAction: { [weak self] in
                    await self?.retryBrewInventoryRefreshOnly()
                }
            )
        }
    }

    func handleAppDidBecomeActive() {
        guard !isPreviewMode, !isUITestMode else { return }
        let watcher = fileSystemWatcher
        Task { await watcher.triggerWakeOrMountReconcile(reason: "app_did_become_active") }
    }
}

import Foundation
import Observation
import RackCore

extension BrewStore {
    // MARK: - Homebrew Maintenance Sheet (`brew autoremove` / `brew cleanup`)

    func openMaintenanceSheet() {
        maintenanceRunAutoremove = true
        maintenanceRunCleanup = true
        maintenanceScrubCache = false
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        maintenanceErrorMessage = nil
        isMaintenanceSheetPresented = true
        scheduleMaintenancePreviewReload()
    }

    func scheduleMaintenancePreviewReload() {
        maintenancePreviewTask?.cancel()
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        maintenanceErrorMessage = nil
        maintenancePreviewTask = Task { @MainActor [weak self] in
            await self?.loadMaintenancePreview()
        }
    }

    func loadMaintenancePreview() async {
        guard let appState else { return }

        maintenancePreviewGeneration &+= 1
        let generation = maintenancePreviewGeneration
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        isLoadingMaintenancePreview = true
        maintenanceErrorMessage = nil
        let scrub = maintenanceScrubCache

        defer {
            if generation == maintenancePreviewGeneration {
                isLoadingMaintenancePreview = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let samplePreview = BrewMaintenancePreview(
                cleanupOutput: scrub
                    ? "Would remove: ~/Library/Caches/Homebrew/downloads/old-tool--1.0.tar.gz (1.8MB)\nWould remove: /opt/homebrew/Cellar/jq/1.7.0 (1.2MB)"
                    : "Would remove: /opt/homebrew/Cellar/jq/1.7.0 (1.2MB)",
                cleanupEntries: scrub
                    ? [
                        "~/Library/Caches/Homebrew/downloads/old-tool--1.0.tar.gz (1.8MB)",
                        "/opt/homebrew/Cellar/jq/1.7.0 (1.2MB)",
                    ]
                    : ["/opt/homebrew/Cellar/jq/1.7.0 (1.2MB)"],
                autoremoveOutput: "Would autoremove 1 unneeded formula:\noniguruma",
                autoremovePackages: ["oniguruma"],
                scrubEnabled: scrub
            )
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = samplePreview
            sanitizedMaintenancePreviewOutput = Self.formatMaintenancePreviewOutput(samplePreview)
            return
        }

        do {
            let preview = try await appState.brewService.previewMaintenance(scrub: scrub)
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = preview
            sanitizedMaintenancePreviewOutput = Self.formatMaintenancePreviewOutput(preview)
        } catch {
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = nil
            sanitizedMaintenancePreviewOutput = ""
            maintenanceErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    func runSelectedMaintenance() {
        guard let appState,
            !isRunningMaintenance,
            maintenanceRunAutoremove || maintenanceRunCleanup,
            hasValidMaintenancePreview
        else { return }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Run Homebrew Maintenance"
            )
            return
        }

        let shouldAutoremove = maintenanceRunAutoremove
        let shouldCleanup = maintenanceRunCleanup
        let shouldScrub = maintenanceScrubCache

        isMaintenanceSheetPresented = false

        if appState.isUITestMode || appState.isPreviewMode {
            syncStatusMessage = String(
                localized: "brew.maintenance.completed",
                defaultValue: "Homebrew maintenance completed.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()
        isRunningMaintenance = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRunningMaintenance = false }

            do throws(RackError) {
                let result = try await appState.brewService.runMaintenance(
                    cleanup: shouldCleanup,
                    autoremove: shouldAutoremove,
                    scrub: shouldScrub,
                    interactiveRunner: appState.terminalRunner
                )
                if !result.inventoryRefreshSucceeded {
                    self.presentInventoryRefreshWarning(
                        targetName: "Homebrew Maintenance",
                        error: result.inventoryRefreshError,
                        using: appState
                    )
                }
                self.refreshAfterMutation()
                guard !result.wasCancelled else { return }
                self.syncStatusMessage = String(
                    localized: "brew.maintenance.completed",
                    defaultValue: "Homebrew maintenance completed.",
                    table: "CoreViews"
                )
            } catch {
                self.refreshAfterMutation()
                appState.errorCenter.present(error, context: "Run Homebrew Maintenance")
            }
        }
    }

    internal static func formatMaintenancePreviewOutput(_ preview: BrewMaintenancePreview) -> String {
        var sections: [String] = []
        let autoremoveTrimmed = preview.autoremoveOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !autoremoveTrimmed.isEmpty {
            sections.append("# brew autoremove -n\n\(autoremoveTrimmed)")
        }
        let cleanupTrimmed = preview.cleanupOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanupTrimmed.isEmpty {
            let header = preview.scrubEnabled ? "# brew cleanup -n -s" : "# brew cleanup -n"
            sections.append("\(header)\n\(cleanupTrimmed)")
        }
        return sanitizeMultilineUntrustedText(sections.joined(separator: "\n\n"), maxLength: 4_000)
    }

}

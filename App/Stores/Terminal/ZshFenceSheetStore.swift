import AppKit
import Foundation
import Observation
import RackCore

extension TerminalStore {
    // MARK: - Managed Fence Apply / Remove Confirmation Flow

    func requestFenceConfirmation(kind: FenceMutationKind) {
        guard let appState else { return }
        errorBannerMessage = nil
        allowSymlinkTargetWrite = false

        do {
            let preview: TextChangePreview =
                switch kind {
                case .apply:
                    try appState.shellConfigStore.previewManagedFenceInjection()
                case .remove:
                    try appState.shellConfigStore.previewManagedFenceRemoval()
                }
            let zshrcURL = appState.paths.targetZshrcURL
            let isSymlink = (try? zshrcURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            let resolvedTarget =
                isSymlink ? zshrcURL.resolvingSymlinksInPath().standardizedFileURL.path : nil
            pendingFenceConfirmation = PendingFenceConfirmation(
                kind: kind,
                preview: preview,
                symlinkPath: isSymlink ? zshrcURL.path : nil,
                symlinkTarget: resolvedTarget
            )
        } catch {
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Preview .zshrc Fenced Block")
        }
    }

    func confirmPendingFenceMutation() async {
        guard let appState, let pending = pendingFenceConfirmation else { return }
        isApplyingFence = true
        errorBannerMessage = nil
        syntaxValidationError = nil
        defer { isApplyingFence = false }

        var activeSyntaxTarget: ShellSyntaxValidationTarget = .targetZshrc
        do {
            if pending.kind == .apply {
                // Ensure `~/.config/cmdrack/shell.zsh` exists and passes `/bin/zsh -n` first.
                activeSyntaxTarget = .managedShellScript
                _ = try await appState.shellConfigStore.syncManagedShellFromStateStore()

                activeSyntaxTarget = .targetZshrc
                let result = try await appState.shellConfigStore.injectManagedFenceIntoZshrc(
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                    expectedSymlinkTarget: pending.symlinkTarget
                )
                lastBackupURL = result.backupURL
                statusBannerMessage = String(
                    localized: "terminal.status.fence_applied",
                    defaultValue: "Applied CmdRack 4-line managed fence to target .zshrc after /bin/zsh -n check.",
                    table: "AuxViews"
                )
            } else {
                activeSyntaxTarget = .targetZshrc
                let result = try await appState.shellConfigStore.removeManagedFenceFromZshrc(
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                    expectedSymlinkTarget: pending.symlinkTarget
                )
                lastBackupURL = result.backupURL
                statusBannerMessage = String(
                    localized: "terminal.status.fence_removed",
                    defaultValue: "Removed CmdRack managed fence from target .zshrc while preserving your settings.",
                    table: "AuxViews"
                )
            }

            pendingFenceConfirmation = nil
            allowSymlinkTargetWrite = false
            await refresh()
        } catch {
            switch error {
            case let .configSymlinkDetected(path, target):
                allowSymlinkTargetWrite = false
                let refreshedPreview: TextChangePreview =
                    switch pending.kind {
                    case .apply:
                        (try? appState.shellConfigStore.previewManagedFenceInjection()) ?? pending.preview
                    case .remove:
                        (try? appState.shellConfigStore.previewManagedFenceRemoval()) ?? pending.preview
                    }
                pendingFenceConfirmation = PendingFenceConfirmation(
                    kind: pending.kind,
                    preview: refreshedPreview,
                    symlinkPath: path,
                    symlinkTarget: target
                )
            case let .shellSyntaxInvalid(stderr):
                syntaxValidationErrorTarget = activeSyntaxTarget
                syntaxValidationError = stderr
                errorBannerMessage = error.localizedDescription()
            default:
                errorBannerMessage = error.localizedDescription()
                appState.errorCenter.present(error, context: "Update Target .zshrc Fence")
            }
        }
    }

    func copyManagedFencedBlock() {
        lastBackupURL = nil
        RackPasteboard.copy(ShellConfigStore.managedFencedBlock + "\n")
        statusBannerMessage = String(
            localized: "terminal.status.fence_copied",
            defaultValue: "Copied the 4-line CmdRack fenced block to the clipboard.",
            table: "AuxViews"
        )
    }

    func copyCurrentPreviewContent() {
        lastBackupURL = nil
        let text: String
        switch selectedPreviewTab {
        case .zshrc:
            text = scanResult?.targetZshrcPreview ?? ""
        case .managedShell:
            text = managedShellPreview
        }
        RackPasteboard.copy(text)
        statusBannerMessage = String(
            localized: "terminal.status.preview_copied",
            defaultValue: "Copied preview text to the clipboard.",
            table: "AuxViews"
        )
    }

    // MARK: - Modern Terminal / CLI Presets (100% Delegated to BrewService)

    func preparePresetInstall(for preset: ShellToolPreset) async {
        guard let appState, planningPresetID == nil else { return }
        presetPlanGeneration &+= 1
        let generation = presetPlanGeneration
        planningPresetID = preset.id
        errorBannerMessage = nil
        defer {
            if generation == presetPlanGeneration {
                planningPresetID = nil
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            var offlinePlans: [BrewMutationPlan] = [
                BrewMutationPlan(
                    action: .install,
                    kind: preset.packageKind,
                    target: preset.brewToken,
                    arguments: preset.packageKind == .cask
                        ? ["install", "--cask", preset.brewToken]
                        : ["install", preset.brewToken],
                    dryRunOutput: "==> Would install \(preset.brewToken)",
                    affectedPackages: [preset.brewToken],
                    requiresElevation: false,
                    elevationReasons: []
                )
            ]
            if preset.id == "starship", starshipStyle == .nerdFont, let companion = preset.companionCaskToken {
                offlinePlans.append(
                    BrewMutationPlan(
                        action: .install,
                        kind: .cask,
                        target: companion,
                        arguments: ["install", "--cask", companion],
                        dryRunOutput: "==> Would install \(companion)",
                        affectedPackages: [companion],
                        requiresElevation: false,
                        elevationReasons: []
                    )
                )
            }
            guard generation == presetPlanGeneration, !Task.isCancelled else { return }
            pendingPresetInstall = PendingPresetInstallPlan(
                preset: preset,
                starshipStyle: starshipStyle,
                plans: offlinePlans,
                registerShellInit: preset.shellInitSnippet != nil
            )
            return
        }

        do {
            var plans: [BrewMutationPlan] = []
            let mainPlan = try await appState.brewService.plan(
                action: .install,
                kind: preset.packageKind,
                target: preset.brewToken
            )
            plans.append(mainPlan)

            if preset.id == "starship", starshipStyle == .nerdFont, let companion = preset.companionCaskToken {
                let fontPlan = try await appState.brewService.plan(
                    action: .install,
                    kind: .cask,
                    target: companion
                )
                plans.append(fontPlan)
            }

            guard generation == presetPlanGeneration, !Task.isCancelled else { return }
            pendingPresetInstall = PendingPresetInstallPlan(
                preset: preset,
                starshipStyle: starshipStyle,
                plans: plans,
                registerShellInit: preset.shellInitSnippet != nil
            )
        } catch {
            guard generation == presetPlanGeneration, !Task.isCancelled else { return }
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Plan Preset Installation")
        }
    }

    func confirmPendingPresetInstall() {
        guard let appState, let pending = pendingPresetInstall, !isInstallingPreset else { return }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Install Terminal Preset"
            )
            return
        }

        // Dismiss modal confirmation sheet immediately BEFORE starting interactive PTY execution
        // so elevated sudo / Touch ID prompts in TerminalDrawerView are never blocked by a modal sheet.
        pendingPresetInstall = nil
        appState.expandAndFocusTerminalDrawer()

        if appState.isUITestMode || appState.isPreviewMode {
            return
        }

        isInstallingPreset = true
        errorBannerMessage = nil

        let planMap = Dictionary(
            uniqueKeysWithValues: pending.plans.map { ("\($0.kind.rawValue):\($0.target)", $0) }
        )
        let recorder = PresetInstallOutcomeRecorder()
        let installer = BrewServicePresetInstaller(
            brewService: appState.brewService,
            interactiveRunner: appState.terminalRunner,
            plannedMutations: planMap,
            recorder: recorder
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isInstallingPreset = false }

            do throws(RackError) {
                let includeCompanion = pending.preset.id == "starship" && pending.starshipStyle == .nerdFont
                _ = try await appState.shellConfigStore.installPreset(
                    id: pending.preset.id,
                    includeCompanionCask: includeCompanion,
                    registerShellInitEntry: pending.registerShellInit,
                    using: installer
                )

                if pending.preset.id == "starship" && pending.starshipStyle == .plainText {
                    try self.applyStarshipPlainTextPresetIfSafe(paths: appState.paths)
                }

                if pending.registerShellInit {
                    let writeResult = try await appState.shellConfigStore.syncManagedShellFromStateStore()
                    self.lastBackupURL = writeResult.backupURL
                    self.syntaxValidationError = nil
                    self.syntaxValidationSucceededAt = Date()
                }

                let refreshFailures = await recorder.inventoryRefreshFailures
                await self.refresh()
                if !refreshFailures.isEmpty {
                    let tokens = refreshFailures.map(\.token).joined(separator: ", ")
                    self.inventoryRefreshWarningMessage = String(
                        localized: "terminal.status.preset_inventory_refresh_warning",
                        defaultValue:
                            "Installed \(tokens), but refreshing Homebrew inventory failed. Refresh Homebrew inventory to update installed badges.",
                        table: "AuxViews"
                    )
                } else {
                    self.inventoryRefreshWarningMessage = nil
                    self.statusBannerMessage = String(
                        localized: "terminal.status.preset_installed",
                        defaultValue: "Installed \(pending.preset.displayName) via Homebrew and synced shell.zsh.",
                        table: "AuxViews"
                    )
                }
            } catch {
                if await recorder.wasCancelled {
                    self.statusBannerMessage = String(
                        localized: "terminal.status.preset_cancelled",
                        defaultValue: "Cancelled installation of \(pending.preset.displayName).",
                        table: "AuxViews"
                    )
                    await self.refresh()
                    return
                }
                self.errorBannerMessage = error.localizedDescription()
                appState.errorCenter.present(error, context: "Install Terminal Preset")
            }
        }
    }

}

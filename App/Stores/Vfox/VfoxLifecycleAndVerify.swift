import AppKit
import Foundation
import Observation
import RackCore

extension VfoxStore {
    func updateAllPlugins() async {
        guard let appState, !isUpdatingPlugins else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Update All vfox Plugins"
            )
            return
        }

        isUpdatingPlugins = true
        statusMessage = nil
        defer { isUpdatingPlugins = false }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.plugin.updated_all",
                defaultValue: "Updated all installed vfox plugins.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.updateAllPlugins()
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            statusMessage = String(
                localized: "vfox.plugin.updated_all",
                defaultValue: "Updated all installed vfox plugins.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Update All vfox Plugins")
        }
    }

    func requestRemovePlugin(_ row: VfoxPluginRowItem) {
        pendingPluginRemoval = VfoxPendingPluginRemoval(
            plugin: row.name,
            installedVersionCount: row.localEntry?.installedVersions.count ?? 0
        )
    }

    func removePlugin(_ plugin: String) async {
        pendingPluginRemoval = nil
        guard let appState, !isRemovingPlugin else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Remove vfox Plugin (\(plugin))"
            )
            return
        }

        isRemovingPlugin = true
        statusMessage = nil
        defer { isRemovingPlugin = false }

        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.remove(plugin.lowercased())
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                availableVersionsResult = nil
            }
            statusMessage = String(
                localized: "vfox.plugin.removed",
                defaultValue: "Removed vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.removePlugin(plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                versionsTask?.cancel()
                availableVersionsResult = nil
            }
            statusMessage = String(
                localized: "vfox.plugin.removed",
                defaultValue: "Removed vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Remove vfox Plugin (\(plugin))")
        }
    }

    func installProjectSDKs() async {
        guard let appState, let projectURL = selectedProjectURL, !isSyncingProjectSDKs else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Install Project SDKs"
            )
            return
        }

        isSyncingProjectSDKs = true
        statusMessage = nil
        defer { isSyncingProjectSDKs = false }

        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.project.install_all_done",
                defaultValue: "Installed SDKs declared in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.installProjectSDKs(
                projectDirectory: projectURL,
                interactiveRunner: appState.terminalRunner
            )
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if result.wasCancelled {
                statusMessage = String(
                    localized: "vfox.project.install_all_cancelled",
                    defaultValue: "Project SDK installation was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.project.install_all_done",
                defaultValue: "Installed SDKs declared in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            appState.errorCenter.present(error, context: "Install Project SDKs (\(projectName))")
        }
    }

    // MARK: - Verify Version in New Terminal (`0o700` Script)

    func verifySelectedPluginInNewTerminal() async {
        guard let appState, let pluginName = selectedPluginName else { return }
        let expectedVersion = selectedLocalEntry?.activeVersion ?? selectedLocalEntry?.installedVersions.first
        let command = VfoxService.verificationCommand(for: pluginName)

        do {
            let scriptURL = try appState.vfoxService.generateVerificationScript(
                for: pluginName,
                expectedVersion: expectedVersion,
                projectDirectory: selectedProjectURL
            )

            if appState.isUITestMode || appState.isPreviewMode {
                lastVerificationMessage = String(
                    localized: "vfox.verify.fixture_ready",
                    defaultValue: "Generated 0700 verification script for '\(command)'.",
                    table: "CoreViews"
                )
                return
            }

            let config = NSWorkspace.OpenConfiguration()
            config.activates = true

            if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                _ = try await NSWorkspace.shared.open(
                    [scriptURL],
                    withApplicationAt: terminalURL,
                    configuration: config
                )
            } else {
                NSWorkspace.shared.open(scriptURL)
            }

            lastVerificationMessage = String(
                localized: "vfox.verify.opened",
                defaultValue: "Opened Terminal to run '\(command)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error: error, context: "Verify Version in New Terminal")
        }
    }

}

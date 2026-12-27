import AppKit
import Foundation
import Observation
import RackCore

extension VfoxStore {
    func clearSelectedProject() async {
        selectedProjectURL = nil
        selectedProjectManifest = VfoxService.ProjectManifest()
        projectContextGeneration &+= 1
        let generation = projectContextGeneration

        guard let appState else { return }
        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            return
        }

        do {
            try await refreshLocalMatrix(
                workingDirectory: nil,
                expectedGeneration: generation,
                using: appState
            )
        } catch {
            if generation == projectContextGeneration {
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            }
        }
    }

    func removeRecentProject(_ path: String) async {
        guard let appState else { return }
        try? appState.stateStore.removeRecentProject(path: path)
        recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? []
        let normalizedPath = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        if selectedProjectURL?.standardizedFileURL.path == normalizedPath {
            await clearSelectedProject()
        }
    }

    func bindProjectVersion(plugin: String, version: String) async {
        guard let appState, let projectURL = selectedProjectURL, !isSwitchingVersion else { return }
        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.project_done",
                defaultValue: "Bound \(sdkSpec) in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.useProjectVersion(
                plugin: plugin,
                version: version,
                projectDirectory: projectURL
            )
            recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? recentProjects
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.project_done",
                defaultValue: "Bound \(sdkSpec) in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox use -p \(plugin)@\(version)")
        }
    }

    // MARK: - Phase 6 Lifecycle Symmetry (Uninstall, Unset, Reinstall, Update/Remove Plugin, Install Project SDKs)

    func requestUninstallVersion(plugin: String, version: String) {
        pendingVersionUninstall = VfoxPendingVersionUninstall(plugin: plugin, version: version)
    }

    func uninstallVersion(plugin: String, version: String) async {
        pendingVersionUninstall = nil
        guard let appState, !isUninstallingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Uninstall vfox SDK (\(plugin)@\(version))"
            )
            return
        }

        isUninstallingVersion = true
        statusMessage = nil
        defer { isUninstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = localMatrix.map { entry in
                guard entry.plugin.caseInsensitiveCompare(plugin) == .orderedSame else { return entry }
                let remaining = entry.installedVersions.filter { $0 != version }
                return VfoxLocalSDKEntry(
                    plugin: entry.plugin,
                    pluginDirectoryPath: entry.pluginDirectoryPath,
                    installedVersions: remaining,
                    activeVersion: entry.activeVersion == version ? remaining.first : entry.activeVersion,
                    requiredVersion: entry.requiredVersion,
                    activeScope: entry.activeScope,
                    isCustomSource: entry.isCustomSource
                )
            }
            rebuildPluginRows()
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.uninstall.completed",
                defaultValue: "Uninstalled \(sdkSpec).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.uninstallVersion(plugin: plugin, version: version)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.uninstall.completed",
                defaultValue: "Uninstalled \(sdkSpec).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Uninstall vfox SDK (\(sdkSpec))")
        }
    }

    func reinstallVersion(plugin: String, version: String) async {
        guard let appState, !isReinstallingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Reinstall vfox SDK (\(plugin)@\(version))"
            )
            return
        }

        isReinstallingVersion = true
        statusMessage = nil
        defer { isReinstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.reinstall.completed",
                defaultValue: "Reinstalled \(sdkSpec).",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.reinstallVersion(
                plugin: plugin,
                version: version,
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
                    localized: "vfox.reinstall.cancelled",
                    defaultValue: "Reinstallation of \(sdkSpec) was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            statusMessage = String(
                localized: "vfox.reinstall.completed",
                defaultValue: "Reinstalled \(sdkSpec).",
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
            appState.errorCenter.present(error, context: "Reinstall vfox SDK (\(sdkSpec))")
        }
    }

    func unuseGlobalVersion(plugin: String) async {
        guard let appState, !isSwitchingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Unset Global vfox Version (\(plugin))"
            )
            return
        }

        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.global_done",
                defaultValue: "Unset global default for \(plugin).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.unuseGlobalVersion(plugin: plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.global_done",
                defaultValue: "Unset global default for \(plugin).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox unuse -g \(plugin)")
        }
    }

    func unuseProjectVersion(plugin: String) async {
        guard let appState, let projectURL = selectedProjectURL, !isSwitchingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Unset Project vfox Version (\(plugin))"
            )
            return
        }

        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.project_done",
                defaultValue: "Removed \(plugin) binding from \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.unuseProjectVersion(plugin: plugin, projectDirectory: projectURL)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.project_done",
                defaultValue: "Removed \(plugin) binding from \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox unuse -p \(plugin)")
        }
    }

    func updatePlugin(_ plugin: String) async {
        guard let appState, !isUpdatingPlugins else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Update vfox Plugin (\(plugin))"
            )
            return
        }

        isUpdatingPlugins = true
        statusMessage = nil
        defer { isUpdatingPlugins = false }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.plugin.updated",
                defaultValue: "Updated vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.updatePlugin(plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                loadVersionsIfInstalled(forceRefresh: true)
            }
            statusMessage = String(
                localized: "vfox.plugin.updated",
                defaultValue: "Updated vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Update vfox Plugin (\(plugin))")
        }
    }

}

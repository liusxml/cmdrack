import AppKit
import Foundation
import Observation
import RackCore

extension VfoxStore {
    // MARK: - Registry Sync

    func syncPluginCatalog() async {
        guard let appState, !isSyncingRegistry else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.sync.offline_ready",
                defaultValue: "Local vfox plugin registry fixture ready.",
                table: "CoreViews"
            )
            return
        }

        isSyncingRegistry = true
        statusMessage = nil
        recoverableErrorMessage = nil
        defer { isSyncingRegistry = false }

        do {
            let result = try await appState.vfoxService.syncPluginCatalog()
            catalogPlugins = try appState.catalogStore.listVfoxPlugins()
            registrySyncState = try appState.catalogStore.syncState(for: .vfoxRegistry)
            rebuildPluginRows()
            hasLoadedCatalog = true
            if !consumePendingPluginSelection() {
                ensureValidSelection()
            }
            statusMessage = String(
                localized: "vfox.sync.completed",
                defaultValue: "Synced \(result.recordCount) vfox plugins in \(result.durationMS) ms.",
                table: "CoreViews"
            )
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync vfox Plugin Registry",
                retryAction: { [weak self] in
                    await self?.syncPluginCatalog()
                }
            )
        }
    }

    // MARK: - Stage 1: Explicit Plugin Addition (Two-Stage Lua Guard)

    func addSelectedPlugin() async {
        guard let pluginName = selectedPluginName else { return }
        await addPlugin(name: pluginName, sourceURL: nil, alias: nil)
    }

    func addPlugin(name: String, sourceURL: URL?, alias: String?) async {
        guard let appState, !isAddingPlugin else { return }
        let targetName =
            (alias?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return }

        isAddingPlugin = true
        statusMessage = nil
        defer { isAddingPlugin = false }

        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.insert(targetName.lowercased())
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            selectedPluginName = targetName
            loadVersionsIfInstalled(forceRefresh: false)
            statusMessage = String(
                localized: "vfox.plugin.added",
                defaultValue: "Added vfox plugin '\(targetName)'. You can now fetch and install versions.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.addPlugin(name: name, sourceURL: sourceURL, alias: alias)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            selectedPluginName = targetName
            loadVersionsIfInstalled(forceRefresh: false)
            statusMessage = String(
                localized: "vfox.plugin.added",
                defaultValue: "Added vfox plugin '\(targetName)'. You can now fetch and install versions.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(
                error,
                context: "Add vfox Plugin (\(targetName))",
                retryAction: { [weak self] in
                    await self?.addPlugin(name: name, sourceURL: sourceURL, alias: alias)
                }
            )
        }
    }

    // MARK: - Stage 2: 12 h Cached Single-Flight Remote Version Loading

    func loadVersionsIfInstalled(forceRefresh: Bool) {
        versionsTask?.cancel()
        guard let appState, let pluginName = selectedPluginName else { return }

        // Strict Stage-1 guard: NEVER run Available Lua hook before plugin is installed.
        guard isSelectedPluginInstalled else {
            availableVersionsResult = nil
            isLoadingVersions = false
            return
        }

        if appState.isUITestMode || appState.isPreviewMode {
            isLoadingVersions = false
            rateLimitNotice = nil
            versionsErrorMessage = nil
            let sampleResult = buildOfflineAvailableVersions(for: pluginName, fromCache: !forceRefresh)
            availableVersionsResult = sampleResult
            if selectedRemoteVersion == nil {
                selectedRemoteVersion = sampleResult.versions.first?.version
            }
            return
        }

        isLoadingVersions = true
        versionsErrorMessage = nil
        if forceRefresh {
            rateLimitNotice = nil
        }

        let targetPlugin = pluginName
        versionsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do throws(RackError) {
                let result = try await appState.vfoxService.availableVersions(
                    for: targetPlugin,
                    forceRefresh: forceRefresh,
                    isBackgroundAutoRefresh: !forceRefresh
                )
                guard !Task.isCancelled, self.selectedPluginName == targetPlugin else { return }

                self.availableVersionsResult = result
                self.isLoadingVersions = false

                if case let .rateLimited(source, retryAfter) = result.fallbackError {
                    self.rateLimitNotice = VfoxRateLimitNotice(
                        source: source,
                        retryAfterSeconds: retryAfter,
                        hasCachedFallback: !result.versions.isEmpty
                    )
                } else {
                    self.rateLimitNotice = nil
                }

                if self.selectedRemoteVersion == nil
                    || !result.versions.contains(where: { $0.version == self.selectedRemoteVersion })
                {
                    self.selectedRemoteVersion = result.versions.first?.version
                }
            } catch let rackError {
                guard !Task.isCancelled, self.selectedPluginName == targetPlugin else { return }
                self.isLoadingVersions = false
                if case let .rateLimited(source, retryAfter) = rackError {
                    self.rateLimitNotice = VfoxRateLimitNotice(
                        source: source,
                        retryAfterSeconds: retryAfter,
                        hasCachedFallback: !(self.availableVersionsResult?.versions.isEmpty ?? true)
                    )
                } else {
                    self.versionsErrorMessage = CredentialRedactor.redact(rackError.localizedDescription())
                }
            }
        }
    }

    // MARK: - Sequential First-Version Install (add -> install -> use -g)

    func installSelectedRemoteVersion() async {
        guard let pluginName = selectedPluginName,
            let version = selectedRemoteVersion,
            !version.isEmpty
        else {
            return
        }
        await installVersion(plugin: pluginName, version: version)
    }

    func installVersion(plugin: String, version: String) async {
        guard let appState, !isInstallingVersion else { return }

        isInstallingVersion = true
        statusMessage = nil
        defer { isInstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.insert(plugin.lowercased())
            localMatrix = buildOfflineFixtureMatrix(additionalInstalled: (plugin: plugin, version: version))
            rebuildPluginRows()
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.install.completed_global",
                defaultValue: "Installed \(sdkSpec) and set as global default.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.installVersion(
                plugin: plugin,
                version: version,
                setGlobalIfFirst: true,
                interactiveRunner: appState.terminalRunner
            )
            if result.wasCancelled {
                statusMessage = String(
                    localized: "vfox.install.cancelled",
                    defaultValue: "Installation of \(sdkSpec) was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            if result.didSetGlobalDefault {
                lastChangedSummary = String(
                    localized: "vfox.install.completed_global",
                    defaultValue: "Installed \(sdkSpec) and set as global default.",
                    table: "CoreViews"
                )
            } else {
                lastChangedSummary = String(
                    localized: "vfox.install.completed",
                    defaultValue: "Installed \(sdkSpec).",
                    table: "CoreViews"
                )
            }
        } catch {
            appState.errorCenter.present(
                error,
                context: "Install vfox SDK (\(plugin)@\(version))"
            )
        }
    }

    // MARK: - Global (`use -g`) & Project `.vfox.toml` (`use -p`) Switching

    func setGlobalVersion(plugin: String, version: String) async {
        guard let appState, !isSwitchingVersion else { return }
        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.global_done",
                defaultValue: "Switched global default for \(plugin) to \(version).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.useGlobalVersion(plugin: plugin, version: version)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.global_done",
                defaultValue: "Switched global default for \(plugin) to \(version).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox use -g \(plugin)@\(version)")
        }
    }

    func requestProjectDirectoryPicker() {
        isProjectImporterPresented = true
    }

    func handleProjectDirectoryImport(_ result: Result<URL, any Error>) async {
        switch result {
        case let .success(chosenURL):
            let accessed = chosenURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    chosenURL.stopAccessingSecurityScopedResource()
                }
            }
            guard isExistingDirectory(chosenURL) else {
                recoverableErrorMessage = String(
                    localized: "vfox.project.invalid_dir",
                    defaultValue: "Selected path is not a valid directory.",
                    table: "CoreViews"
                )
                return
            }
            await selectProjectDirectory(chosenURL)
        case let .failure(error):
            if let cocoaError = error as? CocoaError, cocoaError.code == .userCancelled {
                return
            }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func selectProjectDirectory(_ url: URL) async {
        guard let appState else { return }
        guard isExistingDirectory(url) || appState.isUITestMode || appState.isPreviewMode else {
            recoverableErrorMessage = String(
                localized: "vfox.project.missing_dir",
                defaultValue: "Project directory no longer exists on disk.",
                table: "CoreViews"
            )
            return
        }

        let normalizedURL = url.standardizedFileURL
        selectedProjectURL = normalizedURL
        selectedProjectManifest = VfoxService.readProjectManifest(in: normalizedURL)
        projectContextGeneration &+= 1
        let generation = projectContextGeneration

        try? appState.stateStore.recordRecentProject(path: normalizedURL.path)
        recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? recentProjects

        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            return
        }

        do {
            try await refreshLocalMatrix(
                workingDirectory: normalizedURL.path,
                expectedGeneration: generation,
                using: appState
            )
        } catch {
            if generation == projectContextGeneration {
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            }
        }
    }

}

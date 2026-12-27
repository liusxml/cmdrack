import AppKit
import Foundation
import Observation
import RackCore

extension VfoxStore {
    // MARK: - Non-Proxy vfox Settings

    func loadVfoxConfig() async {
        guard let appState else { return }
        configLoadGeneration &+= 1
        let generation = configLoadGeneration
        isLoadingVfoxConfig = true
        hasLoadedVfoxConfig = false
        vfoxConfigLoadError = nil
        vfoxConfigStatusMessage = nil

        defer {
            if generation == configLoadGeneration {
                isLoadingVfoxConfig = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            configPathMode = "baseline"
            configLegacyVersionFileEnabled = true
            configLegacyVersionFileStrategy = "specified"
            configSDKPath = ""
            hasLoadedVfoxConfig = true
            return
        }

        do {
            let snapshot = try await appState.vfoxService.readConfig()
            guard generation == configLoadGeneration else { return }
            configPathMode = snapshot.pathMode ?? "baseline"
            configLegacyVersionFileEnabled = snapshot.legacyVersionFileEnabled
            configLegacyVersionFileStrategy = snapshot.legacyVersionFileStrategy ?? "specified"
            configSDKPath = snapshot.sdkPath ?? ""
            hasLoadedVfoxConfig = true
        } catch {
            guard generation == configLoadGeneration else { return }
            hasLoadedVfoxConfig = false
            let message = CredentialRedactor.redact(error.localizedDescription())
            vfoxConfigLoadError = message
            appState.errorCenter.present(
                error,
                context: "Read vfox Configuration",
                retryAction: { [weak self] in
                    await self?.loadVfoxConfig()
                }
            )
        }
    }

    func saveVfoxConfig(includeAdvanced: Bool) async {
        guard let appState, hasLoadedVfoxConfig, !isLoadingVfoxConfig, !isSavingVfoxConfig else { return }
        isSavingVfoxConfig = true
        vfoxConfigStatusMessage = nil
        defer { isSavingVfoxConfig = false }

        if appState.isUITestMode || appState.isPreviewMode {
            vfoxConfigStatusMessage = String(
                localized: "vfox.config.saved",
                defaultValue: "Saved vfox configuration.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.setConfig(
                key: "legacyVersionFile.enable",
                value: configLegacyVersionFileEnabled ? "true" : "false"
            )
            try await appState.vfoxService.setConfig(
                key: "legacyVersionFile.strategy",
                value: configLegacyVersionFileStrategy
            )
            if includeAdvanced {
                try await appState.vfoxService.setConfig(key: "path.mode", value: configPathMode)
                let trimmedPath = configSDKPath.trimmingCharacters(in: .whitespacesAndNewlines)
                try await appState.vfoxService.setConfig(
                    key: "storage.sdkPath",
                    value: trimmedPath.isEmpty ? nil : trimmedPath
                )
            }
            vfoxConfigStatusMessage = String(
                localized: "vfox.config.saved",
                defaultValue: "Saved vfox configuration.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Save vfox Configuration")
        }
    }

    // MARK: - Helpers

    internal func refreshLocalMatrix(
        workingDirectory: String?,
        expectedGeneration: UInt64,
        using appState: AppShellState
    ) async throws(RackError) {
        let updated = try await appState.vfoxService.localSDKMatrix(workingDirectory: workingDirectory)
        guard expectedGeneration == projectContextGeneration else { return }
        localMatrix = updated
        rebuildPluginRows()
    }

    internal func prefersLocalEntry(
        _ candidate: VfoxLocalSDKEntry,
        over existing: VfoxLocalSDKEntry,
        primaryPluginsRoot: String?
    ) -> Bool {
        let candidateInPrimary = isPath(candidate.pluginDirectoryPath, insideDirectory: primaryPluginsRoot)
        let existingInPrimary = isPath(existing.pluginDirectoryPath, insideDirectory: primaryPluginsRoot)
        if candidateInPrimary != existingInPrimary {
            return candidateInPrimary
        }

        let candidateHasDir = candidate.pluginDirectoryPath != nil
        let existingHasDir = existing.pluginDirectoryPath != nil
        if candidateHasDir != existingHasDir {
            return candidateHasDir
        }

        let candidateHasActive = candidate.activeVersion != nil
        let existingHasActive = existing.activeVersion != nil
        if candidateHasActive != existingHasActive {
            return candidateHasActive
        }

        if candidate.installedVersions.count != existing.installedVersions.count {
            return candidate.installedVersions.count > existing.installedVersions.count
        }

        return candidate.plugin == candidate.plugin.lowercased()
            && existing.plugin != existing.plugin.lowercased()
    }

    internal func isPath(_ path: String?, insideDirectory rootPath: String?) -> Bool {
        guard let path, !path.isEmpty, let rootPath, !rootPath.isEmpty else { return false }
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let normalizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        return normalizedPath.hasPrefix(prefix)
    }

    internal func isExistingDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    internal func subscribeToEventBus(appState: AppShellState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .vfox
                switch event {
                case .vfoxInventoryChanged:
                    if isActive {
                        await self.loadAll()
                    } else {
                        self.needsRefresh = true
                    }
                case let .catalogUpdated(source, _, _) where source == .vfoxRegistry:
                    if isActive {
                        await self.loadAll()
                    } else {
                        self.needsRefresh = true
                    }
                case .preferencesChanged:
                    if isActive, self.isVfoxConfigSheetPresented {
                        await self.loadVfoxConfig()
                    } else if !isActive {
                        self.needsRefresh = true
                    }
                case .brewInventoryChanged, .caskInventoryChanged, .catalogUpdated,
                    .diagnosticsUpdated, .proxyConfigChanged, .shellConfigChanged,
                    .activeTaskChanged, .networkStatusChanged:
                    break
                }
            }
        }
    }

    // MARK: - Offline UI Test & Preview Fixtures

    internal func buildOfflineFixtureMatrix(
        additionalInstalled: (plugin: String, version: String)? = nil
    ) -> [VfoxLocalSDKEntry] {
        var entries: [VfoxLocalSDKEntry] = []
        for plugin in fixtureInstalledPlugins.sorted() {
            if plugin == "nodejs" {
                var versions = ["22.14.0", "20.18.1"]
                if let extra = additionalInstalled, extra.plugin.lowercased() == "nodejs",
                    !versions.contains(extra.version)
                {
                    versions.insert(extra.version, at: 0)
                }
                entries.append(
                    VfoxLocalSDKEntry(
                        plugin: "nodejs",
                        pluginDirectoryPath: "~/.vfox/plugin/nodejs",
                        installedVersions: versions,
                        activeVersion: "22.14.0",
                        requiredVersion: selectedProjectURL != nil ? "22.14.0" : nil,
                        activeScope: selectedProjectURL != nil ? "project" : "global"
                    )
                )
            } else {
                let versions: [String] =
                    if let extra = additionalInstalled, extra.plugin.lowercased() == plugin {
                        [extra.version]
                    } else {
                        []
                    }
                entries.append(
                    VfoxLocalSDKEntry(
                        plugin: plugin,
                        pluginDirectoryPath: "~/.vfox/plugin/\(plugin)",
                        installedVersions: versions,
                        activeVersion: versions.first,
                        activeScope: versions.isEmpty ? nil : "global"
                    )
                )
            }
        }
        return entries
    }

    internal func buildOfflineAvailableVersions(
        for plugin: String,
        fromCache: Bool
    ) -> VfoxAvailableVersionsResult {
        let versions: [VfoxAvailableVersionDTO]
        switch plugin.lowercased() {
        case "nodejs":
            versions = [
                VfoxAvailableVersionDTO(
                    version: "22.14.0",
                    note: "LTS (Jod)",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.9.2")]
                ),
                VfoxAvailableVersionDTO(
                    version: "22.13.1",
                    note: "LTS",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.9.2")]
                ),
                VfoxAvailableVersionDTO(
                    version: "20.18.1",
                    note: "LTS (Iron)",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.8.2")]
                ),
                VfoxAvailableVersionDTO(version: "18.20.7", note: "Maintenance LTS"),
            ]
        case "python":
            versions = [
                VfoxAvailableVersionDTO(version: "3.13.2", note: "Latest"),
                VfoxAvailableVersionDTO(version: "3.12.9", note: "Stable"),
                VfoxAvailableVersionDTO(version: "3.11.11", note: "Security"),
            ]
        case "golang":
            versions = [
                VfoxAvailableVersionDTO(version: "1.24.0", note: "Latest"),
                VfoxAvailableVersionDTO(version: "1.23.6", note: "Stable"),
            ]
        default:
            versions = [
                VfoxAvailableVersionDTO(version: "1.0.0", note: "Latest")
            ]
        }

        return VfoxAvailableVersionsResult(
            plugin: plugin,
            versions: versions,
            fromCache: fromCache,
            isStale: false,
            fetchedAt: Date()
        )
    }
}

import AppKit
import Foundation
import KeyboardShortcuts
import Observation
import RackCore
import UniformTypeIdentifiers

extension QuickLaunchStore {
    func resetForCleanup(rebindTo appState: AppShellState) {
        stopListening()
        self.appState = appState
        hasStarted = false
        needsRefresh = true
        aliases = []
        discoveredApps = []
        appExistsByPath = [:]
        iconCache.removeAll()
        searchQuery = ""
        originFilter = .all
        isLoading = false
        isSaving = false
        hasPendingShellSync = false
        statusBannerMessage = nil
        errorBannerMessage = nil
        isEditorSheetPresented = false
        isAppImporterPresented = false
        selectedAliasID = nil
        aliasPendingDeletion = nil
        eventSubscription.start(on: appState.eventBus) { [weak self] event in
            guard let self else { return }
            switch event {
            case .caskInventoryChanged, .shellConfigChanged, .brewInventoryChanged:
                if self.appState?.selectedSection == .quickLaunch {
                    let rescan = !(self.appState?.isPreviewMode == true || self.appState?.isUITestMode == true)
                    await self.refresh(rescanApplications: rescan)
                } else {
                    self.needsRefresh = true
                }
            default:
                break
            }
        }
    }

    func stopListening() {
        refreshRevision &+= 1
        isLoading = false
        eventSubscription.stop()
        validationTask?.cancel()
        validationTask = nil
    }

    // MARK: - Loading & Refresh

    func refresh(rescanApplications: Bool) async {
        guard let appState else { return }
        refreshRevision &+= 1
        let revision = refreshRevision
        isLoading = true
        errorBannerMessage = nil
        defer {
            if revision == refreshRevision {
                isLoading = false
            }
        }

        refreshShortcutHint()

        do {
            let loadedAliases: [LaunchAlias]
            let loadedApps: [InstalledAppRecord]

            if appState.isPreviewMode || appState.isUITestMode {
                loadedAliases = try await appState.quickLaunchEngine.listAliases(enabledOnly: false)
                let currentIndex = await appState.quickLaunchEngine.currentIndex()
                let existingApps = currentIndex.search(query: "", limit: 500).map(\.app)
                loadedApps = existingApps.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                guard revision == refreshRevision, !Task.isCancelled else { return }
                let rebuiltIndex = QuickLaunchIndex(apps: loadedApps, aliases: loadedAliases)
                await appState.quickLaunchEngine.loadIndex(apps: loadedApps, aliases: loadedAliases)
                guard revision == refreshRevision, !Task.isCancelled else { return }
                appState.quickLauncherController.updateIndex(rebuiltIndex)
            } else {
                let updatedIndex = try await appState.quickLaunchEngine.refreshIndex(
                    rescanApplications: rescanApplications
                )
                loadedAliases = try await appState.quickLaunchEngine.listAliases(enabledOnly: false)
                loadedApps = updatedIndex.search(query: "", limit: 1000).map(\.app).sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                guard revision == refreshRevision, !Task.isCancelled else { return }
                appState.quickLauncherController.updateIndex(updatedIndex)
            }

            let targetPaths = Array(Set(loadedAliases.map(\.targetPath)))
            let existenceMap = await Self.computeAppExistenceMap(for: targetPaths)
            let pendingShellSync = await appState.quickLaunchEngine.hasPendingShellSync
            guard revision == refreshRevision, !Task.isCancelled else { return }
            aliases = loadedAliases
            discoveredApps = loadedApps
            appExistsByPath = existenceMap
            hasPendingShellSync = pendingShellSync
        } catch {
            guard revision == refreshRevision, !Task.isCancelled else { return }
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Load Quick Launch Registry") { [weak self] in
                await self?.refresh(rescanApplications: rescanApplications)
            }
        }
    }

    func refreshShortcutHint() {
        if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleQuickLauncher) {
            shortcutHint = shortcut.description
            return
        }
        if let appState, let stored = try? appState.stateStore.quickLaunchDefaultHotkeyHint(), !stored.isEmpty {
            shortcutHint = stored
        } else {
            shortcutHint = StateStore.defaultQuickLaunchHotkeyHint
        }
    }

    func setAliasEnabled(_ alias: LaunchAlias, enabled: Bool) async {
        guard let appState, !isSaving else { return }
        isSaving = true
        errorBannerMessage = nil
        defer { isSaving = false }

        do {
            _ = try await appState.quickLaunchEngine.updateAlias(
                id: alias.id,
                enabled: enabled,
                syncShellConfig: true
            )
            await refresh(rescanApplications: false)
        } catch {
            await handleMutationError(error, context: "Toggle Quick Launch Alias", appState: appState)
        }
    }

    func setSyncTerminalFunction(_ alias: LaunchAlias, sync: Bool) async {
        guard let appState, !isSaving else { return }
        isSaving = true
        errorBannerMessage = nil
        defer { isSaving = false }

        do {
            _ = try await appState.quickLaunchEngine.updateAlias(
                id: alias.id,
                syncTerminalFunc: sync,
                syncShellConfig: true
            )
            statusBannerMessage =
                sync
                ? String(
                    localized: "quicklaunch.status.zsh_sync_on",
                    defaultValue: "Enabled Zsh function '\(alias.alias)' in shell.zsh.",
                    table: "AuxViews"
                )
                : String(
                    localized: "quicklaunch.status.zsh_sync_off",
                    defaultValue: "Disabled Zsh function '\(alias.alias)' in shell.zsh.",
                    table: "AuxViews"
                )
            await refresh(rescanApplications: false)
        } catch {
            await handleMutationError(error, context: "Sync Quick Launch Terminal Function", appState: appState)
        }
    }

    func confirmDeletePendingAlias() async {
        guard let target = aliasPendingDeletion else { return }
        await deleteAlias(target)
    }

    func deleteAlias(_ target: LaunchAlias) async {
        guard let appState, !isSaving else { return }
        if aliasPendingDeletion?.id == target.id {
            aliasPendingDeletion = nil
        }
        isSaving = true
        errorBannerMessage = nil
        defer { isSaving = false }

        do {
            try await appState.quickLaunchEngine.deleteAlias(id: target.id, syncShellConfig: true)
            if selectedAliasID == target.id {
                selectedAliasID = nil
            }
            statusBannerMessage = String(
                localized: "quicklaunch.status.deleted",
                defaultValue: "Removed short alias '\(target.alias)'.",
                table: "AuxViews"
            )
            await refresh(rescanApplications: false)
        } catch {
            await handleMutationError(error, context: "Delete Quick Launch Alias", appState: appState)
        }
    }

    func copyAlias(_ alias: String) {
        RackPasteboard.copy(alias)
        statusBannerMessage = String(
            localized: "quicklaunch.status.copied_alias",
            defaultValue: "Copied short alias '\(alias)' to the clipboard.",
            table: "AuxViews"
        )
    }

    func pruneOrphanedAutoAliases() async {
        guard let appState, !isSaving else { return }
        isSaving = true
        errorBannerMessage = nil
        defer { isSaving = false }

        do {
            let removed = try await appState.quickLaunchEngine.pruneOrphanedAutoCaskAliases(syncShellConfig: true)
            if removed.isEmpty {
                statusBannerMessage = String(
                    localized: "quicklaunch.status.prune_none",
                    defaultValue: "No orphaned auto-Cask aliases found.",
                    table: "AuxViews"
                )
            } else {
                let count = removed.count
                statusBannerMessage = String(
                    localized: "quicklaunch.status.prune_removed",
                    defaultValue: "Cleaned \(count) orphaned auto-Cask alias(es).",
                    table: "AuxViews"
                )
            }
            await refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
        } catch {
            await handleMutationError(error, context: "Prune Orphaned Aliases", appState: appState)
        }
    }

    // MARK: - App Launch, Icons & Finder Helpers

    func retryPendingShellSync() async {
        guard let appState, !isSaving else { return }
        isSaving = true
        errorBannerMessage = nil
        defer { isSaving = false }

        do {
            _ = try await appState.quickLaunchEngine.retryPendingShellSync()
            hasPendingShellSync = await appState.quickLaunchEngine.hasPendingShellSync
            statusBannerMessage = String(
                localized: "quicklaunch.status.shell_resynced",
                defaultValue: "Synced quick-launch Zsh functions to ~/.config/cmdrack/shell.zsh.",
                table: "AuxViews"
            )
            await refresh(rescanApplications: false)
        } catch {
            hasPendingShellSync = await appState.quickLaunchEngine.hasPendingShellSync
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Sync Quick Launch Functions to shell.zsh") { [weak self] in
                await self?.retryPendingShellSync()
            }
        }
    }

    func dismissStatusBanner() {
        statusBannerMessage = nil
    }

    func launchApplication(at targetPath: String) {
        let url = URL(fileURLWithPath: targetPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                self?.appState?.errorCenter.present(error: error, context: "Launch Application")
            }
        }
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func icon(for path: String) -> NSImage {
        if let cached = iconCache[path] {
            return cached
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 32, height: 32)
        iconCache[path] = image
        return image
    }

    func targetAppExists(at path: String) -> Bool {
        appExistsByPath[path] ?? true
    }

    internal nonisolated static func computeAppExistenceMap(for paths: [String]) async -> [String: Bool] {
        guard !paths.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            var map: [String: Bool] = [:]
            map.reserveCapacity(paths.count)
            for path in paths {
                let url = URL(fileURLWithPath: path)
                map[path] = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != nil
            }
            return map
        }.value
    }

    static func displayName(forTargetPath targetPath: String) -> String {
        let url = URL(fileURLWithPath: targetPath)
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? targetPath : stem
    }

}

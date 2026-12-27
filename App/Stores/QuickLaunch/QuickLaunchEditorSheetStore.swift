import AppKit
import Foundation
import KeyboardShortcuts
import Observation
import RackCore
import UniformTypeIdentifiers

extension QuickLaunchStore {
    // MARK: - Alias CRUD & Toggles

    func openAddSheet() {
        validationTask?.cancel()
        validationTask = nil
        editorSessionID = UUID()
        editingAlias = nil
        draftAliasText = ""
        draftTargetPath = ""
        draftTargetDisplayName = ""
        draftBundleID = nil
        draftSyncTerminalFunc = true
        appPickerSearchQuery = ""
        validationIssue = nil
        isAliasValidated = false
        isEditorSheetPresented = true
    }

    func openEditSheet(for alias: LaunchAlias) {
        validationTask?.cancel()
        validationTask = nil
        editorSessionID = UUID()
        editingAlias = alias
        draftAliasText = alias.alias
        draftTargetPath = alias.targetPath
        draftTargetDisplayName = Self.displayName(forTargetPath: alias.targetPath)
        draftBundleID = alias.bundleID
        draftSyncTerminalFunc = alias.syncTerminalFunc
        appPickerSearchQuery = ""
        validationIssue = nil
        isAliasValidated = false
        isEditorSheetPresented = true
        scheduleDraftValidation()
    }

    func dismissEditorSheet() {
        validationTask?.cancel()
        validationTask = nil
        editorSessionID = UUID()
        editingAlias = nil
        isAppImporterPresented = false
        isEditorSheetPresented = false
    }

    func selectDiscoveredApp(_ app: InstalledAppRecord) {
        draftTargetPath = app.path
        draftTargetDisplayName = app.name
        draftBundleID = app.bundleID

        if editingAlias == nil && draftAliasText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let existing = Set(aliases.map { $0.alias.lowercased() })
            if let suggested = QuickLaunchEngine.suggestAlias(forAppName: app.name, existingAliases: existing) {
                draftAliasText = suggested
            }
        }
        scheduleDraftValidation()
    }

    func requestApplicationPicker() {
        isAppImporterPresented = true
    }

    func handleApplicationImport(_ result: Result<URL, any Error>) {
        switch result {
        case let .success(selectedURL):
            let accessed = selectedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    selectedURL.stopAccessingSecurityScopedResource()
                }
            }
            guard selectedURL.pathExtension.lowercased() == "app" else { return }
            let record = QuickLaunchEngine.readAppBundleRecord(at: selectedURL)
            selectDiscoveredApp(record)
        case let .failure(error):
            if (error as? CocoaError)?.code == .userCancelled {
                return
            }
            appState?.errorCenter.present(error: error, context: "Choose Application Bundle")
        }
    }

    func validateDraftAliasNow() async {
        guard let appState else { return }
        let sessionID = editorSessionID
        let candidate = draftAliasText
        let excludingID = editingAlias?.id

        do {
            let issue = try await appState.quickLaunchEngine.validateAlias(candidate, excludingID: excludingID)
            guard editorSessionID == sessionID,
                isEditorSheetPresented,
                draftAliasText == candidate,
                editingAlias?.id == excludingID
            else {
                return
            }
            validationIssue = issue
            isAliasValidated = (issue == nil)
        } catch {
            guard editorSessionID == sessionID,
                isEditorSheetPresented,
                draftAliasText == candidate,
                editingAlias?.id == excludingID
            else {
                return
            }
            isAliasValidated = false
            errorBannerMessage = error.localizedDescription()
        }
    }

    func saveDraftAlias() async {
        guard let appState, !isSaving else { return }

        let sessionID = editorSessionID
        let capturedEditing = editingAlias
        let capturedAlias = normalizedDraftAlias
        let capturedTargetPath = draftTargetPath
        let capturedTargetDisplayName = draftTargetDisplayName
        let capturedBundleID = draftBundleID
        let capturedSyncTerminal = draftSyncTerminalFunc

        isSaving = true
        defer { isSaving = false }

        await validateDraftAliasNow()
        guard editorSessionID == sessionID,
            isEditorSheetPresented,
            editingAlias?.id == capturedEditing?.id,
            normalizedDraftAlias == capturedAlias,
            draftTargetPath == capturedTargetPath,
            draftSyncTerminalFunc == capturedSyncTerminal,
            isTargetPathValid,
            isAliasValidated,
            validationIssue == nil,
            !capturedAlias.isEmpty
        else {
            return
        }

        errorBannerMessage = nil
        statusBannerMessage = nil

        do {
            if let existing = capturedEditing {
                let updated = try await appState.quickLaunchEngine.updateAlias(
                    id: existing.id,
                    newAlias: capturedAlias,
                    syncTerminalFunc: capturedSyncTerminal,
                    syncShellConfig: true
                )
                statusBannerMessage = String(
                    localized: "quicklaunch.status.updated",
                    defaultValue: "Updated short alias '\(updated.alias)' and synced configuration.",
                    table: "AuxViews"
                )
            } else {
                let created = try await appState.quickLaunchEngine.createManualAlias(
                    alias: capturedAlias,
                    targetPath: capturedTargetPath,
                    bundleID: capturedBundleID,
                    syncTerminalFunc: capturedSyncTerminal,
                    syncShellConfig: true
                )
                statusBannerMessage = String(
                    localized: "quicklaunch.status.created",
                    defaultValue: "Added short alias '\(created.alias)' for \(capturedTargetDisplayName).",
                    table: "AuxViews"
                )
            }

            if editorSessionID == sessionID {
                dismissEditorSheet()
            }
            await refresh(rescanApplications: false)
        } catch {
            await reloadRegistryPreservingBanners()
            let mutationCommitted: Bool =
                if let existing = capturedEditing {
                    aliases.contains {
                        $0.id == existing.id
                            && $0.alias.lowercased() == capturedAlias
                            && $0.syncTerminalFunc == capturedSyncTerminal
                    }
                } else {
                    aliases.contains {
                        $0.alias.lowercased() == capturedAlias && $0.targetPath == capturedTargetPath
                    }
                }

            errorBannerMessage = error.localizedDescription()
            if mutationCommitted && hasPendingShellSync {
                if editorSessionID == sessionID {
                    dismissEditorSheet()
                }
                statusBannerMessage = String(
                    localized: "quicklaunch.status.saved_pending_sync",
                    defaultValue:
                        "Saved short alias '\(capturedAlias)', but syncing shell.zsh failed. Use Retry Sync to update terminal functions.",
                    table: "AuxViews"
                )
                appState.errorCenter.present(error, context: "Sync Quick Launch Functions to shell.zsh") {
                    [weak self] in
                    await self?.retryPendingShellSync()
                }
            } else {
                appState.errorCenter.present(error, context: "Save Quick Launch Alias")
            }
        }
    }

    // MARK: - Private Validation & State Reload Helpers

    internal func handleMutationError(_ error: RackError, context: String, appState: AppShellState) async {
        await reloadRegistryPreservingBanners()
        errorBannerMessage = error.localizedDescription()
        if hasPendingShellSync {
            appState.errorCenter.present(error, context: "Sync Quick Launch Functions to shell.zsh") { [weak self] in
                await self?.retryPendingShellSync()
            }
        } else {
            appState.errorCenter.present(error, context: context)
        }
    }

    internal func reloadRegistryPreservingBanners() async {
        guard let appState else { return }
        refreshRevision &+= 1
        let revision = refreshRevision
        do {
            let loadedAliases = try await appState.quickLaunchEngine.listAliases(enabledOnly: false)
            let currentIndex = await appState.quickLaunchEngine.currentIndex()
            let loadedApps = currentIndex.search(query: "", limit: 1000).map(\.app).sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            guard revision == refreshRevision else { return }
            let rebuiltIndex = QuickLaunchIndex(apps: loadedApps, aliases: loadedAliases)
            await appState.quickLaunchEngine.loadIndex(apps: loadedApps, aliases: loadedAliases)
            guard revision == refreshRevision else { return }
            appState.quickLauncherController.updateIndex(rebuiltIndex)
            let targetPaths = Array(Set(loadedAliases.map(\.targetPath)))
            let existenceMap = await Self.computeAppExistenceMap(for: targetPaths)
            let pendingShellSync = await appState.quickLaunchEngine.hasPendingShellSync
            guard revision == refreshRevision else { return }
            aliases = loadedAliases
            discoveredApps = loadedApps
            appExistsByPath = existenceMap
            hasPendingShellSync = pendingShellSync
        } catch {
            let pendingShellSync = await appState.quickLaunchEngine.hasPendingShellSync
            guard revision == refreshRevision else { return }
            hasPendingShellSync = pendingShellSync
        }
    }

    internal func scheduleDraftValidation() {
        validationTask?.cancel()
        validationTask = Task { @MainActor [weak self] in
            await self?.validateDraftAliasNow()
        }
    }
}

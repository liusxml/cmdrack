import AppKit
import Foundation
import KeyboardShortcuts
import Observation
import RackCore
import UniformTypeIdentifiers

enum QuickLaunchOriginFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case autoCask
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            String(localized: "quicklaunch.filter.all", defaultValue: "All", table: "AuxViews")
        case .autoCask:
            String(localized: "quicklaunch.filter.auto_cask", defaultValue: "Auto Cask", table: "AuxViews")
        case .manual:
            String(localized: "quicklaunch.filter.manual", defaultValue: "Manual", table: "AuxViews")
        }
    }
}

@Observable
@MainActor
final class QuickLaunchStore {
    // MARK: - Published View State

    private(set) var aliases: [LaunchAlias] = [] {
        didSet {
            recomputeDerivedAliases()
        }
    }
    private(set) var discoveredApps: [InstalledAppRecord] = [] {
        didSet {
            recomputeFilteredDiscoveredApps()
        }
    }
    var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            recomputeFilteredAliases()
        }
    }
    var originFilter: QuickLaunchOriginFilter = .all {
        didSet {
            guard originFilter != oldValue else { return }
            recomputeFilteredAliases()
        }
    }
    var shortcutHint = StateStore.defaultQuickLaunchHotkeyHint

    // MARK: - Cached Derived Collections & Precomputed Existence Map

    private(set) var filteredAliases: [LaunchAlias] = []
    private(set) var filteredDiscoveredApps: [InstalledAppRecord] = []
    private(set) var autoCaskCount = 0
    private(set) var manualCount = 0
    private(set) var syncedToTerminalCount = 0
    private(set) var appExistsByPath: [String: Bool] = [:]

    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var hasPendingShellSync = false
    private(set) var statusBannerMessage: String?
    private(set) var errorBannerMessage: String?

    // MARK: - Add / Edit Sheet State

    var isEditorSheetPresented = false {
        didSet {
            if !isEditorSheetPresented && oldValue {
                validationTask?.cancel()
                validationTask = nil
                editorSessionID = UUID()
                editingAlias = nil
                isAppImporterPresented = false
            }
        }
    }
    var isAppImporterPresented = false
    var selectedAliasID: String?
    private(set) var editingAlias: LaunchAlias?
    var draftAliasText = "" {
        didSet {
            if isEditorSheetPresented {
                scheduleDraftValidation()
            }
        }
    }
    var draftTargetPath = ""
    var draftTargetDisplayName = ""
    var draftBundleID: String?
    var draftSyncTerminalFunc = true
    var appPickerSearchQuery = "" {
        didSet {
            guard appPickerSearchQuery != oldValue else { return }
            recomputeFilteredDiscoveredApps()
        }
    }

    private(set) var validationIssue: AliasValidationIssue?
    private(set) var isAliasValidated = false
    var aliasPendingDeletion: LaunchAlias?

    // MARK: - Internal Handles

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored private var validationTask: Task<Void, Never>?
    @ObservationIgnored private var editorSessionID = UUID()
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var refreshRevision: UInt64 = 0

    deinit {
        validationTask?.cancel()
    }

    // MARK: - Derived Property Caching

    private func recomputeDerivedAliases() {
        var autoCount = 0
        var manual = 0
        var synced = 0
        for entry in aliases {
            switch entry.origin {
            case .autoCask:
                autoCount += 1
            case .manual:
                manual += 1
            }
            if entry.enabled && entry.syncTerminalFunc {
                synced += 1
            }
        }
        autoCaskCount = autoCount
        manualCount = manual
        syncedToTerminalCount = synced
        recomputeFilteredAliases()
    }

    private func recomputeFilteredAliases() {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        filteredAliases = aliases.filter { entry in
            switch originFilter {
            case .all:
                break
            case .autoCask:
                guard entry.origin == .autoCask else { return false }
            case .manual:
                guard entry.origin == .manual else { return false }
            }

            guard !trimmedQuery.isEmpty else { return true }

            let appName = Self.displayName(forTargetPath: entry.targetPath).lowercased()
            if entry.alias.lowercased().contains(trimmedQuery) || appName.contains(trimmedQuery)
                || entry.targetPath.lowercased().contains(trimmedQuery)
            {
                return true
            }
            if let caskToken = entry.caskToken?.lowercased(), caskToken.contains(trimmedQuery) {
                return true
            }
            if let bundleID = entry.bundleID?.lowercased(), bundleID.contains(trimmedQuery) {
                return true
            }
            return false
        }
    }

    private func recomputeFilteredDiscoveredApps() {
        let trimmed = appPickerSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            filteredDiscoveredApps = discoveredApps
            return
        }
        filteredDiscoveredApps = discoveredApps.filter { app in
            app.name.lowercased().contains(trimmed)
                || app.path.lowercased().contains(trimmed)
                || (app.bundleID?.lowercased().contains(trimmed) ?? false)
        }
    }

    // MARK: - Computed Properties

    var normalizedDraftAlias: String {
        draftAliasText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isTargetPathValid: Bool {
        let trimmed = draftTargetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.lowercased().hasSuffix(".app")
    }

    var canSaveDraft: Bool {
        !isSaving && isTargetPathValid && isAliasValidated && validationIssue == nil && !normalizedDraftAlias.isEmpty
    }

    var generatedTerminalFunctionPreview: String? {
        guard draftSyncTerminalFunc, !normalizedDraftAlias.isEmpty, isTargetPathValid, validationIssue == nil else {
            return nil
        }
        let quotedPath = ShellConfigStore.posixSingleQuoted(draftTargetPath)
        let name = normalizedDraftAlias
        return "(( ! $+commands[\(name)] && ! $+aliases[\(name)] && ! $+builtins[\(name)] "
            + "&& ! $+functions[\(name)] )) && function \(name) { open -a \(quotedPath) \"$@\"; }"
    }

    var validationFeedbackMessage: String? {
        guard let issue = validationIssue else { return nil }
        switch issue {
        case .empty:
            return String(
                localized: "quicklaunch.validation.empty",
                defaultValue: "Enter a 2–16 character short alias starting with a lowercase letter.",
                table: "AuxViews"
            )
        case .invalidFormat:
            return String(
                localized: "quicklaunch.validation.invalid_format",
                defaultValue: "Use 2–16 lowercase letters, digits, '-' or '_', starting with a letter.",
                table: "AuxViews"
            )
        case let .reservedCommand(command):
            return String(
                localized: "quicklaunch.validation.reserved",
                defaultValue: "'\(command)' is a reserved POSIX/CLI command or stop-word and cannot be shadowed.",
                table: "AuxViews"
            )
        case let .alreadyInUse(existingTargetPath):
            let appName = Self.displayName(forTargetPath: existingTargetPath)
            return String(
                localized: "quicklaunch.validation.already_in_use",
                defaultValue: "Alias is already assigned to \(appName).",
                table: "AuxViews"
            )
        }
    }

    // MARK: - Lifecycle & Event Bus Subscription

    func activate(with appState: AppState) async {
        let needsBind = self.appState !== appState || !eventSubscription.isActive
        self.appState = appState
        eventSubscription.ensureStarted(on: appState.eventBus, force: needsBind) { [weak self] event in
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
        if !hasStarted {
            needsRefresh = false
            await refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            if !Task.isCancelled {
                hasStarted = true
            } else {
                needsRefresh = true
            }
        } else if needsRefresh {
            needsRefresh = false
            await refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            if Task.isCancelled {
                needsRefresh = true
            }
        } else {
            refreshShortcutHint()
        }
    }

    func bind(to appState: AppState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppState) {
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

    private nonisolated static func computeAppExistenceMap(for paths: [String]) async -> [String: Bool] {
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

    // MARK: - Private Validation & State Reload Helpers

    private func handleMutationError(_ error: RackError, context: String, appState: AppState) async {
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

    private func reloadRegistryPreservingBanners() async {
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

    private func scheduleDraftValidation() {
        validationTask?.cancel()
        validationTask = Task { @MainActor [weak self] in
            await self?.validateDraftAliasNow()
        }
    }
}

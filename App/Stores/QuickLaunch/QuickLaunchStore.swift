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

    var aliases: [LaunchAlias] = [] {
        didSet {
            recomputeDerivedAliases()
        }
    }
    var discoveredApps: [InstalledAppRecord] = [] {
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

    var filteredAliases: [LaunchAlias] = []
    var filteredDiscoveredApps: [InstalledAppRecord] = []
    var autoCaskCount = 0
    var manualCount = 0
    var syncedToTerminalCount = 0
    var appExistsByPath: [String: Bool] = [:]

    var isLoading = false
    var isSaving = false
    var hasPendingShellSync = false
    var statusBannerMessage: String?
    var errorBannerMessage: String?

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
    var editingAlias: LaunchAlias?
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

    var validationIssue: AliasValidationIssue?
    var isAliasValidated = false
    var aliasPendingDeletion: LaunchAlias?

    // MARK: - Internal Handles

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored internal var validationTask: Task<Void, Never>?
    @ObservationIgnored internal var editorSessionID = UUID()
    @ObservationIgnored internal var iconCache: [String: NSImage] = [:]
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false
    @ObservationIgnored internal var refreshRevision: UInt64 = 0

    deinit {
        validationTask?.cancel()
    }

    // MARK: - Derived Property Caching

    internal func recomputeDerivedAliases() {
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

    internal func recomputeFilteredAliases() {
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

    internal func recomputeFilteredDiscoveredApps() {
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

    func activate(with appState: AppShellState) async {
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

    func bind(to appState: AppShellState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

}

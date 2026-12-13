import AppKit
import Foundation
import Observation
import RackCore

enum TerminalPreviewTab: String, CaseIterable, Identifiable, Sendable {
    case zshrc
    case managedShell

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zshrc:
            String(localized: "terminal.preview.tab.zshrc", defaultValue: "Target .zshrc", table: "AuxViews")
        case .managedShell:
            String(
                localized: "terminal.preview.tab.managed_shell",
                defaultValue: "Managed shell.zsh",
                table: "AuxViews"
            )
        }
    }
}

enum StarshipPromptStyle: String, CaseIterable, Identifiable, Sendable {
    case nerdFont
    case plainText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nerdFont:
            String(
                localized: "terminal.starship.style.nerd_font",
                defaultValue: "Nerd Font (JetBrains Mono)",
                table: "AuxViews"
            )
        case .plainText:
            String(
                localized: "terminal.starship.style.plain_text",
                defaultValue: "Plain Text Preset",
                table: "AuxViews"
            )
        }
    }
}

enum FenceMutationKind: String, Sendable, Equatable {
    case apply
    case remove
}

enum ShellSyntaxValidationTarget: Sendable, Equatable {
    case managedShellScript
    case targetZshrc
}

struct PendingFenceConfirmation: Identifiable, Sendable, Equatable {
    let id = UUID()
    let kind: FenceMutationKind
    let preview: TextChangePreview
    let symlinkPath: String?
    let symlinkTarget: String?

    var isSymlinkTarget: Bool {
        symlinkPath != nil
    }
}

struct PendingPresetInstallPlan: Identifiable, Sendable, Equatable {
    var id: String { preset.id }
    let preset: ShellToolPreset
    let starshipStyle: StarshipPromptStyle
    let plans: [BrewMutationPlan]
    let registerShellInit: Bool

    var requiresElevation: Bool {
        plans.contains(where: \.requiresElevation)
    }

    var combinedDryRunOutput: String {
        plans.map { plan in
            let header = "# brew \(plan.arguments.joined(separator: " "))"
            return plan.dryRunOutput.isEmpty ? header : "\(header)\n\(plan.dryRunOutput)"
        }.joined(separator: "\n\n")
    }
}

private actor PresetInstallOutcomeRecorder {
    private(set) var wasCancelled = false
    private(set) var inventoryRefreshFailures: [(token: String, error: RackError?)] = []

    func markCancelled() {
        wasCancelled = true
    }

    func recordInventoryRefreshFailure(token: String, error: RackError?) {
        inventoryRefreshFailures.append((token: token, error: error))
    }
}

private struct BrewServicePresetInstaller: PresetPackageInstalling {
    let brewService: BrewService
    let interactiveRunner: any InteractiveCommandRunning
    let plannedMutations: [String: BrewMutationPlan]
    let recorder: PresetInstallOutcomeRecorder

    func installPresetPackage(token: String, kind: PackageKind) async throws(RackError) {
        let key = "\(kind.rawValue):\(token)"
        let plan: BrewMutationPlan
        if let cached = plannedMutations[key] {
            plan = cached
        } else {
            plan = try await brewService.plan(action: .install, kind: kind, target: token)
        }
        let result = try await brewService.execute(plan: plan, interactiveRunner: interactiveRunner)
        if result.wasCancelled {
            await recorder.markCancelled()
            throw .commandFailed(
                command: "brew install \(token)",
                exitCode: 130,
                stderrSummary: "Installation of \(token) was cancelled."
            )
        }
        if !result.inventoryRefreshSucceeded {
            await recorder.recordInventoryRefreshFailure(token: token, error: result.inventoryRefreshError)
        }
    }
}

@Observable
@MainActor
final class TerminalStore {
    // MARK: - Startup Chain & Preview State

    private(set) var scanResult: ZshStartupChainScanResult?
    private(set) var managedShellPreview = ""
    private(set) var managedShellExistsOnDisk = false
    private(set) var managedShellHasPendingChanges = false {
        didSet {
            appState?.updateSidebarBadges(hasPendingShellSync: managedShellHasPendingChanges)
        }
    }
    var selectedPreviewTab: TerminalPreviewTab = .zshrc
    var requestedFocusSection: TerminalFocusSection?

    // MARK: - Presets & Installed State

    let presets: [ShellToolPreset] = ShellConfigStore.builtInPresets
    private(set) var installedFormulaTokens: Set<String> = []
    private(set) var installedCaskTokens: Set<String> = []
    var starshipStyle: StarshipPromptStyle = .nerdFont
    private(set) var planningPresetID: String?
    var pendingPresetInstall: PendingPresetInstallPlan?
    private(set) var isInstallingPreset = false

    // MARK: - Managed Entries (Env / Alias / Preset Init)

    private(set) var shellEntries: [ShellEntry] = [] {
        didSet {
            recomputeDerivedShellEntries()
        }
    }
    private(set) var envEntries: [ShellEntry] = []
    private(set) var aliasEntries: [ShellEntry] = []
    private(set) var presetInitEntriesByPresetID: [String: ShellEntry] = [:]

    // Inline Env Editor Draft
    private(set) var editingEnvEntryID: String?
    var envNameDraft = "" {
        didSet {
            envDraftRevision &+= 1
            validateEnvNameDraft()
        }
    }
    var envValueDraft = "" {
        didSet { envDraftRevision &+= 1 }
    }
    private(set) var envValidationMessage: String?

    // Inline Alias Editor Draft
    private(set) var editingAliasEntryID: String?
    var aliasNameDraft = "" {
        didSet {
            aliasDraftRevision &+= 1
            validateAliasNameDraft()
        }
    }
    var aliasValueDraft = "" {
        didSet { aliasDraftRevision &+= 1 }
    }
    private(set) var aliasValidationMessage: String?

    // MARK: - Fence Diff Confirmation & Syntax Feedback

    var pendingFenceConfirmation: PendingFenceConfirmation?
    var allowSymlinkTargetWrite = false
    private(set) var isApplyingFence = false

    private(set) var isLoading = false
    private(set) var isSavingShell = false
    private(set) var isRefreshingInventory = false
    private(set) var syntaxValidationError: String?
    private(set) var syntaxValidationErrorTarget: ShellSyntaxValidationTarget = .managedShellScript
    private(set) var syntaxValidationSucceededAt: Date?
    private(set) var inventoryRefreshWarningMessage: String?
    private(set) var statusBannerMessage: String?
    private(set) var lastBackupURL: URL?
    private(set) var errorBannerMessage: String?

    // MARK: - Internal Handles

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored private var envDraftRevision = 0
    @ObservationIgnored private var aliasDraftRevision = 0
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var presetPlanGeneration: UInt64 = 0

    // MARK: - Derived Property Caching

    private func recomputeDerivedShellEntries() {
        var envs: [ShellEntry] = []
        var aliases: [ShellEntry] = []
        var presetInits: [String: ShellEntry] = [:]
        for entry in shellEntries {
            switch entry.kind {
            case .env:
                envs.append(entry)
            case .alias:
                aliases.append(entry)
            case .presetInit:
                let key = entry.presetID ?? entry.name
                presetInits[key] = entry
            }
        }
        envEntries = envs
        aliasEntries = aliases
        presetInitEntriesByPresetID = presetInits
    }

    // MARK: - Computed Properties

    var targetZshrcPath: String {
        appState?.paths.targetZshrcURL.path ?? "~/.zshrc"
    }

    var managedShellPath: String {
        appState?.paths.managedShellFileURL.path ?? "~/.config/cmdrack/shell.zsh"
    }

    var targetZshrcSnapshot: ZshStartupFileSnapshot? {
        scanResult?.files.first { $0.role == .zshrc }
    }

    var canSaveEnvDraft: Bool {
        let trimmedName = envNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !isSavingShell && !trimmedName.isEmpty && envValidationMessage == nil
    }

    var canSaveAliasDraft: Bool {
        let trimmedName = aliasNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = aliasValueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !isSavingShell && !trimmedName.isEmpty && !trimmedValue.isEmpty && aliasValidationMessage == nil
    }

    var canConfirmFenceMutation: Bool {
        guard let pending = pendingFenceConfirmation, !isApplyingFence else { return false }
        if pending.isSymlinkTarget && !allowSymlinkTargetWrite {
            return false
        }
        return pending.preview.hasChanges
    }

    func isPresetInstalled(_ preset: ShellToolPreset) -> Bool {
        switch preset.packageKind {
        case .formula:
            installedFormulaTokens.contains(preset.brewToken)
        case .cask:
            installedCaskTokens.contains(preset.brewToken)
        }
    }

    func isPresetShellInitEnabled(_ preset: ShellToolPreset) -> Bool {
        presetInitEntriesByPresetID[preset.id]?.enabled == true
    }

    // MARK: - Lifecycle & Event Bus

    func activate(with appState: AppState) async {
        let needsBind = self.appState !== appState || !eventSubscription.isActive
        self.appState = appState
        eventSubscription.ensureStarted(on: appState.eventBus, force: needsBind) { [weak self] event in
            guard let self else { return }
            switch event {
            case .shellConfigChanged, .brewInventoryChanged, .caskInventoryChanged, .vfoxInventoryChanged:
                if self.appState?.selectedSection == .terminal {
                    await self.refresh()
                } else {
                    self.needsRefresh = true
                }
            default:
                break
            }
        }
        if !hasStarted {
            needsRefresh = false
            await refresh()
            if !Task.isCancelled {
                hasStarted = true
            } else {
                needsRefresh = true
            }
        } else if needsRefresh {
            needsRefresh = false
            await refresh()
            if Task.isCancelled {
                needsRefresh = true
            }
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
        requestedFocusSection = nil
        scanResult = nil
        managedShellPreview = ""
        managedShellExistsOnDisk = false
        managedShellHasPendingChanges = false
        installedFormulaTokens = []
        installedCaskTokens = []
        shellEntries = []
        editingEnvEntryID = nil
        envNameDraft = ""
        envValueDraft = ""
        envValidationMessage = nil
        editingAliasEntryID = nil
        aliasNameDraft = ""
        aliasValueDraft = ""
        aliasValidationMessage = nil
        pendingFenceConfirmation = nil
        allowSymlinkTargetWrite = false
        pendingPresetInstall = nil
        syntaxValidationError = nil
        syntaxValidationSucceededAt = nil
        inventoryRefreshWarningMessage = nil
        statusBannerMessage = nil
        lastBackupURL = nil
        errorBannerMessage = nil
        eventSubscription.start(on: appState.eventBus) { [weak self] event in
            guard let self else { return }
            switch event {
            case .shellConfigChanged, .brewInventoryChanged, .caskInventoryChanged, .vfoxInventoryChanged:
                if self.appState?.selectedSection == .terminal {
                    await self.refresh()
                } else {
                    self.needsRefresh = true
                }
            default:
                break
            }
        }
    }

    func stopListening() {
        presetPlanGeneration &+= 1
        planningPresetID = nil
        eventSubscription.stop()
    }

    // MARK: - Refresh

    func refresh() async {
        guard let appState else { return }
        isLoading = true
        errorBannerMessage = nil
        defer { isLoading = false }

        do {
            let chain = try appState.shellConfigStore.scanStartupChain()
            let entries = try appState.stateStore.listShellEntries(enabledOnly: false)
            let launchAliases = try appState.stateStore.listLaunchAliases(enabledOnly: true)
            let installed = try appState.catalogStore.listInstalledInventory()

            scanResult = chain
            shellEntries = entries
            installedFormulaTokens = Set(installed.filter { $0.kind == .formula }.map(\.token))
            installedCaskTokens = Set(installed.filter { $0.kind == .cask }.map(\.token))

            let shellFileURL = appState.paths.managedShellFileURL
            managedShellExistsOnDisk =
                (try? shellFileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true

            let preview = try appState.shellConfigStore.previewManagedShellScript(
                entries: entries,
                launchAliases: launchAliases
            )
            managedShellHasPendingChanges = preview.hasChanges
            let maskedEntries = entries.map { entry in
                let safeValue: String =
                    if entry.kind == .env && Self.isSensitiveEnvVarName(entry.name) {
                        "[REDACTED]"
                    } else {
                        CredentialRedactor.redact(entry.value)
                    }
                return ShellEntry(
                    id: entry.id,
                    kind: entry.kind,
                    name: entry.name,
                    value: safeValue,
                    presetID: entry.presetID,
                    enabled: entry.enabled,
                    sortOrder: entry.sortOrder
                )
            }
            let displayScript = try appState.shellConfigStore.renderManagedShellScript(
                entries: maskedEntries,
                launchAliases: launchAliases
            )
            managedShellPreview = CredentialRedactor.redact(displayScript)
        } catch {
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Inspect Terminal Configuration") { [weak self] in
                await self?.refresh()
            }
        }
    }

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

    func retryInventoryRefreshOnly() async {
        guard let appState, !isRefreshingInventory else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Refresh Homebrew Inventory"
            )
            return
        }

        isRefreshingInventory = true
        errorBannerMessage = nil
        defer { isRefreshingInventory = false }

        do {
            _ = try await appState.brewService.refreshInstalledInventory()
            inventoryRefreshWarningMessage = nil
            statusBannerMessage = String(
                localized: "terminal.status.inventory_refreshed",
                defaultValue: "Refreshed Homebrew installed inventory.",
                table: "AuxViews"
            )
            await refresh()
        } catch {
            inventoryRefreshWarningMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Refresh Homebrew Inventory") { [weak self] in
                await self?.retryInventoryRefreshOnly()
            }
        }
    }

    func dismissInventoryRefreshWarning() {
        inventoryRefreshWarningMessage = nil
    }

    func togglePresetInitEntry(for preset: ShellToolPreset, enabled: Bool) async {
        guard let appState, let snippet = preset.shellInitSnippet else { return }
        let existing = presetInitEntriesByPresetID[preset.id]
        let sortOrder =
            existing?.sortOrder
            ?? (ShellConfigStore.builtInPresets.firstIndex(where: { $0.id == preset.id }) ?? 0)
        let updatedEntry = ShellEntry(
            id: existing?.id ?? "preset:\(preset.id)",
            kind: .presetInit,
            name: preset.id,
            value: existing?.value ?? snippet,
            presetID: preset.id,
            enabled: enabled,
            sortOrder: sortOrder
        )

        await commitShellEntryMutation(
            updatedEntry,
            deleteID: nil,
            appState: appState,
            successMessage: enabled
                ? String(
                    localized: "terminal.status.preset_init_on",
                    defaultValue: "Enabled \(preset.displayName) initialization in shell.zsh.",
                    table: "AuxViews"
                )
                : String(
                    localized: "terminal.status.preset_init_off",
                    defaultValue: "Disabled \(preset.displayName) initialization in shell.zsh.",
                    table: "AuxViews"
                )
        )
    }

    // MARK: - Environment Variable Editor

    func beginNewEnvEntry() {
        envDraftRevision &+= 1
        editingEnvEntryID = nil
        envNameDraft = ""
        envValueDraft = ""
        envValidationMessage = nil
    }

    func beginEditingEnvEntry(_ entry: ShellEntry) {
        envDraftRevision &+= 1
        editingEnvEntryID = entry.id
        envNameDraft = entry.name
        envValueDraft = entry.value
        validateEnvNameDraft()
    }

    func validateEnvNameDraft() {
        let trimmed = envNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            envValidationMessage = nil
            return
        }

        do {
            try ShellConfigStore.validateEnvVarName(trimmed)
            if let conflict = envEntries.first(where: { $0.name == trimmed && $0.id != editingEnvEntryID }) {
                envValidationMessage = String(
                    localized: "terminal.validation.env_duplicate",
                    defaultValue: "Environment variable '\(conflict.name)' already exists.",
                    table: "AuxViews"
                )
                return
            }
            envValidationMessage = nil
        } catch {
            switch error {
            case let .forbiddenEnvVarOverwrite(name):
                envValidationMessage = String(
                    localized: "terminal.validation.env_forbidden",
                    defaultValue: "Overwriting protected variable '\(name)' (PATH/HOME/SHELL) is blocked.",
                    table: "AuxViews"
                )
            case let .invalidEnvVarName(name):
                envValidationMessage = String(
                    localized: "terminal.validation.env_invalid",
                    defaultValue:
                        "'\(name)' is not a valid POSIX identifier (use letters, digits, and '_' starting with a letter or '_').",
                    table: "AuxViews"
                )
            default:
                envValidationMessage = error.localizedDescription()
            }
        }
    }

    func saveEnvDraft() async {
        guard let appState, !isSavingShell else { return }
        validateEnvNameDraft()
        let trimmedName = envNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, envValidationMessage == nil else {
            if trimmedName.isEmpty {
                envValidationMessage = String(
                    localized: "terminal.validation.env_empty",
                    defaultValue: "Enter an environment variable name.",
                    table: "AuxViews"
                )
            }
            return
        }

        let savedRevision = envDraftRevision
        let existing = editingEnvEntryID.flatMap { id in shellEntries.first(where: { $0.id == id }) }
        let entry = ShellEntry(
            id: existing?.id ?? UUID().uuidString,
            kind: .env,
            name: trimmedName,
            value: envValueDraft,
            presetID: nil,
            enabled: existing?.enabled ?? true,
            sortOrder: existing?.sortOrder ?? nextSortOrder(for: .env)
        )

        let succeeded = await commitShellEntryMutation(
            entry,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.env_saved",
                defaultValue: "Saved environment variable '\(entry.name)' and verified shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
        if succeeded && envDraftRevision == savedRevision {
            beginNewEnvEntry()
        }
    }

    // MARK: - Alias Editor

    func beginNewAliasEntry() {
        aliasDraftRevision &+= 1
        editingAliasEntryID = nil
        aliasNameDraft = ""
        aliasValueDraft = ""
        aliasValidationMessage = nil
    }

    func beginEditingAliasEntry(_ entry: ShellEntry) {
        aliasDraftRevision &+= 1
        editingAliasEntryID = entry.id
        aliasNameDraft = entry.name
        aliasValueDraft = entry.value
        validateAliasNameDraft()
    }

    func validateAliasNameDraft() {
        let trimmed = aliasNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            aliasValidationMessage = nil
            return
        }

        guard ShellConfigStore.isValidZshAliasOrFunctionName(trimmed) else {
            aliasValidationMessage = String(
                localized: "terminal.validation.alias_invalid",
                defaultValue:
                    "'\(trimmed)' is not a valid Zsh alias name (start with a letter or '_', use letters, digits, '_', '-', or '.').",
                table: "AuxViews"
            )
            return
        }

        if let conflict = aliasEntries.first(where: { $0.name == trimmed && $0.id != editingAliasEntryID }) {
            aliasValidationMessage = String(
                localized: "terminal.validation.alias_duplicate",
                defaultValue: "Alias '\(conflict.name)' already exists.",
                table: "AuxViews"
            )
            return
        }
        aliasValidationMessage = nil
    }

    func saveAliasDraft() async {
        guard let appState, !isSavingShell else { return }
        validateAliasNameDraft()
        let trimmedName = aliasNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = aliasValueDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedName.isEmpty, !trimmedValue.isEmpty, aliasValidationMessage == nil else {
            if trimmedName.isEmpty || trimmedValue.isEmpty {
                aliasValidationMessage = String(
                    localized: "terminal.validation.alias_empty",
                    defaultValue: "Enter both an alias name and target command.",
                    table: "AuxViews"
                )
            }
            return
        }

        let savedRevision = aliasDraftRevision
        let existing = editingAliasEntryID.flatMap { id in shellEntries.first(where: { $0.id == id }) }
        let entry = ShellEntry(
            id: existing?.id ?? UUID().uuidString,
            kind: .alias,
            name: trimmedName,
            value: trimmedValue,
            presetID: nil,
            enabled: existing?.enabled ?? true,
            sortOrder: existing?.sortOrder ?? nextSortOrder(for: .alias)
        )

        let succeeded = await commitShellEntryMutation(
            entry,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.alias_saved",
                defaultValue: "Saved alias '\(entry.name)' and verified shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
        if succeeded && aliasDraftRevision == savedRevision {
            beginNewAliasEntry()
        }
    }

    // MARK: - Toggle, Delete & Explicit Sync (`shell.zsh`)

    func setEntryEnabled(_ entry: ShellEntry, enabled: Bool) async {
        guard let appState else { return }
        let updated = ShellEntry(
            id: entry.id,
            kind: entry.kind,
            name: entry.name,
            value: entry.value,
            presetID: entry.presetID,
            enabled: enabled,
            sortOrder: entry.sortOrder
        )
        await commitShellEntryMutation(
            updated,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.shell_synced",
                defaultValue: "Validated and updated ~/.config/cmdrack/shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
    }

    func deleteEntry(_ entry: ShellEntry) async {
        guard let appState, !isSavingShell else { return }
        let succeeded = await commitShellEntryMutation(
            nil,
            deleteID: entry.id,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.entry_deleted",
                defaultValue: "Removed '\(entry.name)' and updated shell.zsh.",
                table: "AuxViews"
            )
        )
        if succeeded {
            if editingEnvEntryID == entry.id {
                beginNewEnvEntry()
            }
            if editingAliasEntryID == entry.id {
                beginNewAliasEntry()
            }
        }
    }

    func syncManagedShellNow() async {
        guard let appState else { return }
        isSavingShell = true
        errorBannerMessage = nil
        syntaxValidationError = nil
        defer { isSavingShell = false }

        do {
            let result = try await appState.shellConfigStore.syncManagedShellFromStateStore()
            lastBackupURL = result.backupURL
            syntaxValidationSucceededAt = Date()
            statusBannerMessage = String(
                localized: "terminal.status.shell_synced",
                defaultValue: "Validated and updated ~/.config/cmdrack/shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
            await refresh()
        } catch {
            handleShellWriteError(error, appState: appState)
        }
    }

    func dismissStatusBanner() {
        statusBannerMessage = nil
        lastBackupURL = nil
    }

    func dismissSyntaxError() {
        syntaxValidationError = nil
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        let reachable = (try? url.checkResourceIsReachable()) == true
        if reachable {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            NSWorkspace.shared.open(parent)
        }
    }

    // MARK: - Display Redaction Helpers

    private static let sensitiveEnvVarExactNames: Set<String> = [
        "HOMEBREW_GITHUB_API_TOKEN",
        "HOMEBREW_DOCKER_REGISTRY_TOKEN",
        "HOMEBREW_GITHUB_PACKAGES_TOKEN",
        "GITHUB_TOKEN",
    ]

    private static let sensitiveEnvVarSuffixes: [String] = [
        "_TOKEN",
        "_SECRET",
        "_PASSWORD",
        "_PASSWD",
        "_API_KEY",
        "_PRIVATE_KEY",
        "_ACCESS_KEY",
        "_AUTH_KEY",
    ]

    static func isSensitiveEnvVarName(_ name: String) -> Bool {
        let upper = name.uppercased()
        if sensitiveEnvVarExactNames.contains(upper) {
            return true
        }
        return sensitiveEnvVarSuffixes.contains { upper.hasSuffix($0) }
    }

    /// Masks sensitive environment variable values BEFORE POSIX single-quoting so values containing
    /// apostrophes (`'`) can never break downstream single-quote redaction regexes.
    static func formatDisplayLine(for entry: ShellEntry, prefix: String) -> String {
        if entry.kind == .env && isSensitiveEnvVarName(entry.name) {
            return "\(prefix)\(entry.name)='[REDACTED]'"
        }
        let safeValue = CredentialRedactor.redact(entry.value)
        return CredentialRedactor.redact(
            "\(prefix)\(entry.name)=\(ShellConfigStore.posixSingleQuoted(safeValue))"
        )
    }

    // MARK: - Private Atomic Write & Validation Helpers

    /// Delegates validation (`/bin/zsh -n`), atomic `shell.zsh` write, `state.db` commit, and rollback
    /// to `ShellConfigStore.applyManagedShellEntryMutation` inside its per-path FIFO serializer.
    @discardableResult
    private func commitShellEntryMutation(
        _ upsertEntry: ShellEntry?,
        deleteID: String?,
        appState: AppState,
        successMessage: String
    ) async -> Bool {
        guard !isSavingShell else { return false }
        isSavingShell = true
        errorBannerMessage = nil
        syntaxValidationError = nil
        defer { isSavingShell = false }

        do {
            let writeResult = try await appState.shellConfigStore.applyManagedShellEntryMutation(
                upsert: upsertEntry,
                deleteID: deleteID
            )
            lastBackupURL = writeResult.backupURL
            syntaxValidationSucceededAt = Date()
            statusBannerMessage = successMessage
            await refresh()
            return true
        } catch {
            handleShellWriteError(error, appState: appState)
            return false
        }
    }

    private func handleShellWriteError(_ error: RackError, appState: AppState) {
        switch error {
        case let .shellSyntaxInvalid(stderr):
            syntaxValidationErrorTarget = .managedShellScript
            syntaxValidationError = stderr
        case .invalidEnvVarName, .forbiddenEnvVarOverwrite:
            envValidationMessage = error.localizedDescription()
        default:
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Validate & Write shell.zsh")
        }
    }

    private func nextSortOrder(for kind: ShellEntryKind) -> Int {
        let maxOrder = shellEntries.filter { $0.kind == kind }.map(\.sortOrder).max() ?? -1
        return maxOrder + 1
    }

    private func applyStarshipPlainTextPresetIfSafe(paths: AppPaths) throws(RackError) {
        let configDir = paths.homeDirectoryURL.appendingPathComponent(".config", isDirectory: true)
        let starshipConfigURL = configDir.appendingPathComponent("starship.toml", isDirectory: false)

        if let dirValues = try? configDir.resourceValues(forKeys: [.isSymbolicLinkKey]),
            dirValues.isSymbolicLink == true
        {
            throw .configSymlinkDetected(
                path: configDir.path,
                target: configDir.resolvingSymlinksInPath().path
            )
        }

        if let values = try? starshipConfigURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
            values.isSymbolicLink == true
        {
            throw .configSymlinkDetected(
                path: starshipConfigURL.path,
                target: starshipConfigURL.resolvingSymlinksInPath().path
            )
        }

        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: configDir, withIntermediateDirectories: true)

            if (try? starshipConfigURL.checkResourceIsReachable()) == true {
                let existingData = try Data(contentsOf: starshipConfigURL)
                let backupDir = paths.backupsDirURL.appendingPathComponent(
                    "starship-\(Int(Date().timeIntervalSince1970))",
                    isDirectory: true
                )
                try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let backupFile = backupDir.appendingPathComponent("starship.toml", isDirectory: false)
                try existingData.write(to: backupFile, options: .atomic)
            }

            let plainTextPreset = """
                # CmdRack Plain Text Starship Preset (no Nerd Font glyphs required)
                add_newline = false

                [character]
                success_symbol = "[>](bold green)"
                error_symbol = "[x](bold red)"

                [git_branch]
                symbol = "git:"

                [nodejs]
                symbol = "node "

                [python]
                symbol = "py "

                [golang]
                symbol = "go "

                [rust]
                symbol = "rs "
                """
            try Data(plainTextPreset.utf8).write(to: starshipConfigURL, options: .atomic)
        } catch {
            throw .ioError(path: starshipConfigURL.path, detail: error.localizedDescription)
        }
    }
}

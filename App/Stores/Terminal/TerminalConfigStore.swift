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

internal actor PresetInstallOutcomeRecorder {
    var wasCancelled = false
    var inventoryRefreshFailures: [(token: String, error: RackError?)] = []

    func markCancelled() {
        wasCancelled = true
    }

    func recordInventoryRefreshFailure(token: String, error: RackError?) {
        inventoryRefreshFailures.append((token: token, error: error))
    }
}

internal struct BrewServicePresetInstaller: PresetPackageInstalling {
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

    var scanResult: ZshStartupChainScanResult?
    var managedShellPreview = ""
    var managedShellExistsOnDisk = false
    var isRollbackSheetPresented = false
    var managedShellHasPendingChanges = false {
        didSet {
            appState?.updateSidebarBadges(hasPendingShellSync: managedShellHasPendingChanges)
        }
    }
    var selectedPreviewTab: TerminalPreviewTab = .zshrc
    var requestedFocusSection: TerminalFocusSection?

    // MARK: - Presets & Installed State

    let presets: [ShellToolPreset] = ShellConfigStore.builtInPresets
    var installedFormulaTokens: Set<String> = []
    var installedCaskTokens: Set<String> = []
    var starshipStyle: StarshipPromptStyle = .nerdFont
    var planningPresetID: String?
    var pendingPresetInstall: PendingPresetInstallPlan?
    var isInstallingPreset = false

    // MARK: - Managed Entries (Env / Alias / Preset Init)

    var shellEntries: [ShellEntry] = [] {
        didSet {
            recomputeDerivedShellEntries()
        }
    }
    var envEntries: [ShellEntry] = []
    var aliasEntries: [ShellEntry] = []
    var presetInitEntriesByPresetID: [String: ShellEntry] = [:]

    // Inline Env Editor Draft
    var editingEnvEntryID: String?
    var envNameDraft = "" {
        didSet {
            envDraftRevision &+= 1
            validateEnvNameDraft()
        }
    }
    var envValueDraft = "" {
        didSet { envDraftRevision &+= 1 }
    }
    var envValidationMessage: String?

    // Inline Alias Editor Draft
    var editingAliasEntryID: String?
    var aliasNameDraft = "" {
        didSet {
            aliasDraftRevision &+= 1
            validateAliasNameDraft()
        }
    }
    var aliasValueDraft = "" {
        didSet { aliasDraftRevision &+= 1 }
    }
    var aliasValidationMessage: String?

    // MARK: - Fence Diff Confirmation & Syntax Feedback

    var pendingFenceConfirmation: PendingFenceConfirmation?
    var allowSymlinkTargetWrite = false
    var isApplyingFence = false

    var isLoading = false
    var isSavingShell = false
    var isRefreshingInventory = false
    var syntaxValidationError: String?
    var syntaxValidationErrorTarget: ShellSyntaxValidationTarget = .managedShellScript
    var syntaxValidationSucceededAt: Date?
    var inventoryRefreshWarningMessage: String?
    var statusBannerMessage: String?
    var lastBackupURL: URL?
    var errorBannerMessage: String?

    // MARK: - Internal Handles

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored internal var envDraftRevision = 0
    @ObservationIgnored internal var aliasDraftRevision = 0
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false
    @ObservationIgnored internal var presetPlanGeneration: UInt64 = 0

    // MARK: - Derived Property Caching

    internal func recomputeDerivedShellEntries() {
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

    func activate(with appState: AppShellState) async {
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

    func bind(to appState: AppShellState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppShellState) {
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

}

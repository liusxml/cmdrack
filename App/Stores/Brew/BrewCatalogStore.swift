import Foundation
import Observation
import RackCore

enum BrewFilterCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case formula
    case cask
    case installed
    case outdated

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            String(localized: "brew.filter.all", defaultValue: "All", table: "CoreViews")
        case .formula:
            String(localized: "brew.filter.formula", defaultValue: "Formula", table: "CoreViews")
        case .cask:
            String(localized: "brew.filter.cask", defaultValue: "Cask", table: "CoreViews")
        case .installed:
            String(localized: "brew.filter.installed", defaultValue: "Installed", table: "CoreViews")
        case .outdated:
            String(localized: "brew.filter.outdated", defaultValue: "Outdated", table: "CoreViews")
        }
    }

    var packageKindFilter: PackageKind? {
        switch self {
        case .formula:
            .formula
        case .cask:
            .cask
        case .all, .installed, .outdated:
            nil
        }
    }

    var catalogStatusFilter: CatalogStatusFilter {
        switch self {
        case .installed:
            .installedOnly
        case .outdated:
            .outdatedOnly
        case .all, .formula, .cask:
            .all
        }
    }

    var accessibilityID: String {
        "cmdrack.brew.filter.\(rawValue)"
    }
}

struct PresentedBrewMutationPlan: Identifiable, Sendable, Equatable {
    let id = UUID()
    let plan: BrewMutationPlan
}

/// Precomputed immutable row snapshot enabling 120 Hz `List(selection:)` diffing without
/// passing `isSelected` or reading mutable inspector state inside `ForEach`.
struct BrewRowSnapshot: Identifiable, Sendable, Equatable {
    let id: String
    let token: String
    let displayName: String
    let kind: PackageKind
    let runtimeOwner: String?
    let hasPkgArtifact: Bool
    let hasService: Bool
    let pinned: Bool
    let sanitizedDescription: String
    let displayVersion: String
    let isVersionInstalled: Bool
    let isInstalled: Bool
    let outdated: Bool
    let disabled: Bool
    let homepageURL: URL?

    init(item: BrewSearchResult, sanitizedDescription: String) {
        self.id = item.id
        self.token = item.record.token
        self.displayName = item.record.displayName
        self.kind = item.record.kind
        self.runtimeOwner = item.record.runtimeOwner
        self.hasPkgArtifact = item.record.hasPkgArtifact
        self.hasService = item.hasService || item.record.hasService
        self.pinned = item.pinned
        self.sanitizedDescription = sanitizedDescription
        if let installedVersion = item.installedVersion {
            self.displayVersion = installedVersion
            self.isVersionInstalled = true
        } else {
            self.displayVersion = item.record.version
            self.isVersionInstalled = false
        }
        self.isInstalled = item.isInstalled
        self.outdated = item.outdated
        self.disabled = item.record.disabled
        self.homepageURL = RackURLValidator.brewCatalogPageURL(for: item.record)
    }
}

/// Per-module `@Observable @MainActor` store for `Apps · brew`.
///
/// Manages 150 ms debounced local FTS5 catalog search, category/status filtering,
/// `RuntimeGuardrail` classification, live `brew info --json=v2` detail inspection,
/// two-stage `--dry-run` planning/execution via `SwiftTermProcessRunner`, and non-proxy
/// `brew.env` recommended/advanced configuration.
@Observable
@MainActor
final class BrewStore {
    static let searchDebounceInterval: Duration = .milliseconds(150)
    static let defaultSearchLimit = 60

    static let quickSearchSuggestions: [String] = [
        "jq",
        "ripgrep",
        "coteditor",
        "ghostty",
        "docker",
        "node",
        "python@3.13",
    ]

    // MARK: - Search & Filter State

    var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue, !isApplyingNavigationIntent else { return }
            scheduleDebouncedSearch()
        }
    }

    var selectedFilter: BrewFilterCategory = .all {
        didSet {
            guard selectedFilter != oldValue, !isApplyingNavigationIntent else { return }
            executeSearchImmediately()
        }
    }

    var results: [BrewSearchResult] = [] {
        didSet {
            recomputeDerivedResultState()
        }
    }
    var isSearching = false
    var catalogFormulaCount = 0
    var catalogCaskCount = 0
    var totalCatalogCount = 0
    var installedCount = 0
    var outdatedCount = 0
    var lastCatalogSyncAt: Date?
    var lastSearchDurationMS: Int?
    var recoverableErrorMessage: String?

    // MARK: - Selection, Guardrail & Inspector Detail

    var isInspectorPresented = true {
        didSet {
            guard isInspectorPresented != oldValue else { return }
            if let appState, appState.isBrewInspectorPresented != isInspectorPresented {
                appState.isBrewInspectorPresented = isInspectorPresented
            }
        }
    }

    var selectedResultID: String? {
        didSet {
            guard selectedResultID != oldValue else { return }
            recomputeSelectedResult()
            handleSelectionChanged()
        }
    }

    var selectedResult: BrewSearchResult?
    var selectedInspectorTab: BrewInspectorTab = .info
    var selectedSourceState: LoadableState<BrewRubySourceDocument> = .idle
    var selectedLinkageState: LoadableState<BrewKegLinkageReport> = .idle
    var rowSnapshots: [BrewRowSnapshot] = []
    var resultsByID: [String: BrewSearchResult] = [:]
    var sanitizedDescriptionsByID: [String: String] = [:]
    var selectedDetail: BrewPackageDetail? {
        didSet {
            recomputeSanitizedSelectedDetail()
        }
    }
    var sanitizedSelectedDetailDescription: String?
    var sanitizedSelectedDetailCaveats: String?
    var sanitizedSelectedDetailHomepage: String?
    var isLoadingDetail = false
    var detailErrorMessage: String?
    var selectedRequiredBy: [String] = []
    var isLoadingRequiredBy = false
    var queryGuardrail: OwnershipClassification?
    var selectedGuardrail: OwnershipClassification?

    // MARK: - Catalog Sync, Pinning, Maintenance & Mutation Sheet State

    var isSyncingCatalog = false
    var syncStatusMessage: String?
    var isPlanningMutation = false
    var isExecutingMutation = false
    var isPinningPackage = false
    var presentedPlan: PresentedBrewMutationPlan? {
        didSet {
            if let dryRunOutput = presentedPlan?.plan.dryRunOutput, !dryRunOutput.isEmpty {
                sanitizedPresentedPlanDryRunOutput = Self.sanitizeMultilineUntrustedText(
                    dryRunOutput,
                    maxLength: 4_000
                )
            } else {
                sanitizedPresentedPlanDryRunOutput = ""
            }
        }
    }
    var sanitizedPresentedPlanDryRunOutput = ""

    // MARK: - Maintenance Sheet State (`brew cleanup` / `brew autoremove`)

    var isMaintenanceSheetPresented = false
    var maintenanceRunAutoremove = true
    var maintenanceRunCleanup = true
    var maintenanceScrubCache = false
    var maintenancePreview: BrewMaintenancePreview?
    var sanitizedMaintenancePreviewOutput = ""
    var isLoadingMaintenancePreview = false
    var isRunningMaintenance = false
    var maintenanceErrorMessage: String?

    // MARK: - Non-Proxy brew.env Settings Sheet State

    var isEnvSettingsPresented = false
    var isServicesSheetPresented = false
    var isTapTrustSheetPresented = false
    var isBundleSheetPresented = false
    var rateLimitRetryAfterSeconds: Int?
    var rateLimitResetDate: Date?
    var envSettings = BrewEnvironmentSettings()
    var cleanupDaysText = "14"
    var autoUpdateSecsText = "86400"
    var downloadConcurrencyText = ""
    var apiDomainText = ""
    var isSavingEnvSettings = false
    var envSettingsStatusMessage: String?
    var envSettingsValidationError: String?

    // MARK: - Internal Wiring

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal var eventTask: Task<Void, Never>?
    @ObservationIgnored internal var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored internal let searchGate = LatestTaskGate()
    @ObservationIgnored internal var detailLoadTask: Task<Void, Never>?
    @ObservationIgnored internal var requiredByLoadTask: Task<Void, Never>?
    @ObservationIgnored internal var sourceLoadTask: Task<Void, Never>?
    @ObservationIgnored internal var linkageLoadTask: Task<Void, Never>?
    @ObservationIgnored internal var maintenancePreviewTask: Task<Void, Never>?
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false
    @ObservationIgnored internal var isApplyingNavigationIntent = false
    @ObservationIgnored internal var pendingSelectedToken: String?
    @ObservationIgnored internal var planGeneration: UInt64 = 0
    @ObservationIgnored internal var maintenancePreviewGeneration: UInt64 = 0

    // MARK: - Derived Properties

    /// Active runtime guardrail classification to surface prominently at the top of search/selection.
    var activeGuardrailClassification: OwnershipClassification? {
        if let selectedGuardrail, selectedGuardrail.shouldRedirectToVfox {
            return selectedGuardrail
        }
        if let queryGuardrail, queryGuardrail.shouldRedirectToVfox {
            return queryGuardrail
        }
        return nil
    }

    func sanitizedDescription(for result: BrewSearchResult) -> String {
        if let cached = sanitizedDescriptionsByID[result.id] {
            return cached
        }
        return CredentialRedactor.sanitizeUntrustedText(result.record.desc, maxLength: 140)
    }

    internal func recomputeDerivedResultState() {
        var sanitized: [String: String] = [:]
        var byID: [String: BrewSearchResult] = [:]
        var snapshots: [BrewRowSnapshot] = []
        sanitized.reserveCapacity(results.count)
        byID.reserveCapacity(results.count)
        snapshots.reserveCapacity(results.count)
        for item in results {
            byID[item.id] = item
            let desc =
                item.record.desc.isEmpty
                ? ""
                : CredentialRedactor.sanitizeUntrustedText(item.record.desc, maxLength: 140)
            if !desc.isEmpty {
                sanitized[item.id] = desc
            }
            snapshots.append(BrewRowSnapshot(item: item, sanitizedDescription: desc))
        }
        resultsByID = byID
        sanitizedDescriptionsByID = sanitized
        rowSnapshots = snapshots
        recomputeSelectedResult()
    }

    internal func recomputeSelectedResult() {
        guard let selectedResultID else {
            selectedResult = nil
            return
        }
        selectedResult = results.first { $0.id == selectedResultID }
    }

    internal func recomputeSanitizedSelectedDetail() {
        guard let detail = selectedDetail else {
            sanitizedSelectedDetailDescription = nil
            sanitizedSelectedDetailCaveats = nil
            sanitizedSelectedDetailHomepage = nil
            return
        }

        if detail.desc.isEmpty {
            sanitizedSelectedDetailDescription = nil
        } else {
            sanitizedSelectedDetailDescription = CredentialRedactor.sanitizeUntrustedText(
                detail.desc,
                maxLength: 320
            )
        }

        if let rawCaveats = detail.caveats,
            !rawCaveats.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            sanitizedSelectedDetailCaveats = Self.sanitizeMultilineUntrustedText(rawCaveats, maxLength: 2_000)
        } else {
            sanitizedSelectedDetailCaveats = nil
        }

        if detail.homepage.isEmpty {
            sanitizedSelectedDetailHomepage = nil
        } else {
            sanitizedSelectedDetailHomepage = CredentialRedactor.sanitizeUntrustedText(
                detail.homepage,
                maxLength: 200
            )
        }
    }

    func dismissSyncStatusMessage() {
        syncStatusMessage = nil
    }

}

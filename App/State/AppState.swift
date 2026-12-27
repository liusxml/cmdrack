import AppKit
import Foundation
import Observation
import RackCore

enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case brew
    case vfox
    case quickLaunch
    case terminal
    case aiMCP

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview:
            String(localized: "nav.overview", defaultValue: "Overview")
        case .brew:
            String(localized: "nav.brew", defaultValue: "Apps · brew")
        case .vfox:
            String(localized: "nav.vfox", defaultValue: "SDKs · vfox")
        case .quickLaunch:
            String(localized: "nav.quick_launch", defaultValue: "Quick Launch")
        case .terminal:
            String(localized: "nav.terminal", defaultValue: "Terminal Tools")
        case .aiMCP:
            String(localized: "nav.ai_mcp", defaultValue: "AI · MCP")
        }
    }

    var subtitle: String {
        switch self {
        case .overview:
            String(
                localized: "section.placeholder.overview",
                defaultValue: "System health, installed counts, Homebrew vulnerability summary, and doctor diagnostics."
            )
        case .brew:
            String(
                localized: "section.placeholder.brew",
                defaultValue:
                    "Local FTS5 Homebrew search, dry-run plans, runtime guardrails, and Formula/Cask lifecycle."
            )
        case .vfox:
            String(
                localized: "section.placeholder.vfox",
                defaultValue:
                    "vfox plugin registry, 12-hour cached remote versions, global defaults, and project .vfox.toml bindings."
            )
        case .quickLaunch:
            String(
                localized: "section.placeholder.quick_launch",
                defaultValue:
                    "Short-alias registry for installed applications synced with Quick Launcher and Zsh functions."
            )
        case .terminal:
            String(
                localized: "section.placeholder.terminal",
                defaultValue:
                    "Zsh startup-chain inspection, modern CLI presets, managed environment variables, and aliases."
            )
        case .aiMCP:
            String(
                localized: "section.placeholder.ai_mcp",
                defaultValue:
                    "Read-only cmdrack CLI symlink, Coding Agent SKILL.md export, Claude Desktop MCP setup, and audit log."
            )
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .brew: "shippingbox"
        case .vfox: "wrench.and.screwdriver"
        case .quickLaunch: "bolt.circle"
        case .terminal: "terminal"
        case .aiMCP: "sparkles"
        }
    }

    var accessibilityID: String {
        switch self {
        case .overview: "cmdrack.nav.overview"
        case .brew: "cmdrack.nav.brew"
        case .vfox: "cmdrack.nav.vfox"
        case .quickLaunch: "cmdrack.nav.quicklaunch"
        case .terminal: "cmdrack.nav.terminal"
        case .aiMCP: "cmdrack.nav.mcp"
        }
    }

    var sectionAccessibilityID: String {
        switch self {
        case .overview: "cmdrack.section.overview"
        case .brew: "cmdrack.section.brew"
        case .vfox: "cmdrack.section.vfox"
        case .quickLaunch: "cmdrack.section.quicklaunch"
        case .terminal: "cmdrack.section.terminal"
        case .aiMCP: "cmdrack.section.mcp"
        }
    }
}

struct PresentedActionPlan: Identifiable, Sendable, Equatable {
    var id: UUID { plan.planID }
    let plan: ActionPlan
    var completedOperationIndices: Set<Int>

    init(plan: ActionPlan, completedOperationIndices: Set<Int> = []) {
        self.plan = plan
        self.completedOperationIndices = completedOperationIndices
    }
}

struct ApprovedPlanOperation: Sendable {
    let index: Int
    let operation: PlanOperation
    let brewPlan: BrewMutationPlan?
}

struct ActivePlanExecutionStatus: Sendable, Equatable {
    let planID: UUID
    let completedCount: Int
    let totalCount: Int
    let currentStepDescription: String
}

/// Global L4 application shell state and shared `RackCore` service container.
///
/// Module-specific lists and search queries belong in dedicated per-module `@Observable @MainActor`
/// Stores (PR 4.2 / PR 4.3); `AppState` owns only cross-cutting shell state, deep-link routing,
/// lightweight foreground `mtime` refresh detection, and shared headless services.
@Observable
@MainActor
final class AppState {
    // MARK: - Shell UI Persistence Keys

    private enum ShellPersistenceKey {
        static let selectedSection = "cmdrack.ui.selectedSection"
        static let brewInspectorPresented = "cmdrack.ui.brewInspectorPresented"
        static let terminalDrawerHeight = "cmdrack.ui.terminalDrawerHeight"
    }

    static let defaultTerminalDrawerHeight: Double = 250
    static let minTerminalDrawerHeight: Double = 180
    static let maxTerminalDrawerHeight: Double = 420

    // MARK: - Global Shell State

    let isUITestMode: Bool
    let isPreviewMode: Bool

    var selectedSection: SidebarSection = .overview {
        didSet {
            guard selectedSection != oldValue else { return }
            persistShellUIStateIfAllowed(key: ShellPersistenceKey.selectedSection, value: selectedSection.rawValue)
        }
    }
    var isBrewInspectorPresented = true {
        didSet {
            guard isBrewInspectorPresented != oldValue else { return }
            persistShellUIStateIfAllowed(
                key: ShellPersistenceKey.brewInspectorPresented,
                value: isBrewInspectorPresented
            )
        }
    }
    var terminalDrawerHeight: Double = AppState.defaultTerminalDrawerHeight {
        didSet {
            let clamped = min(max(terminalDrawerHeight, Self.minTerminalDrawerHeight), Self.maxTerminalDrawerHeight)
            if clamped != terminalDrawerHeight {
                terminalDrawerHeight = clamped
                return
            }
            guard terminalDrawerHeight != oldValue else { return }
            persistShellUIStateIfAllowed(key: ShellPersistenceKey.terminalDrawerHeight, value: terminalDrawerHeight)
        }
    }

    var viewMode: UIViewMode = .recommended
    var isQuickLaunchEnabled = true
    var isOnline = true
    var activeTask: ActiveTaskSnapshot?
    var isTerminalDrawerExpanded = false
    var isOnboardingPresented = false
    var pendingPlanReview: PresentedActionPlan?
    var isSelfUpgradeAlertPresented = false
    private(set) var pendingSelfUpgradeCommand = BrewService.selfUpgradeTerminalCommand
    private(set) var queuedPlanReviews: [PresentedActionPlan] = []
    private(set) var activePlanExecution: ActivePlanExecutionStatus?
    private(set) var isWorkflowRunning = false
    private(set) var isCleaningManagedData = false
    private(set) var isOnboardingMutating = false
    var lastDeepLinkError: String?
    private(set) var searchFocusTrigger = 0
    private(set) var refreshTrigger = 0
    private(set) var foregroundRefreshToken = 0
    private(set) var lastExternalChangeTimestamp: Date?
    private(set) var sidebarBadges = SidebarBadgesSnapshot()

    // MARK: - Hoisted Per-Module Workspace Stores

    let workspaceStores = WorkspaceStores()

    // MARK: - Shared RackCore Service Container

    private(set) var paths: AppPaths
    private(set) var databaseManager: DatabaseManager
    private(set) var stateStore: StateStore
    private(set) var catalogStore: CatalogStore
    private(set) var planStore: PlanStore
    private(set) var eventBus: RackEventBus
    private(set) var engineCoordinator: EngineCoordinator
    private(set) var commandRunner: StructuredPipeRunner
    private(set) var httpFetcher: EphemeralHTTPFetcher
    private(set) var diagnosticsLogger: DiagnosticsLogger
    private(set) var environmentProbeService: EnvironmentProbeService
    private(set) var proxySyncService: ProxySyncService
    private(set) var runtimeGuardrail: RuntimeGuardrail
    private(set) var brewService: BrewService
    private(set) var vfoxService: VfoxService
    private(set) var shellConfigStore: ShellConfigStore
    private(set) var quickLaunchEngine: QuickLaunchEngine
    private(set) var aiClientConfigAdapter: AIClientConfigAdapter

    // MARK: - L4 Coordinators & Runners

    let errorCenter: ErrorCenter
    private(set) var terminalRunner: SwiftTermProcessRunner
    private(set) var quickLauncherController: QuickLauncherPanelController
    private(set) var onboardingCoordinator: OnboardingCoordinator

    // MARK: - Lifecycle Tracking

    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var isRestoringShellState = false
    @ObservationIgnored private var eventBusTask: Task<Void, Never>?
    @ObservationIgnored private var caskSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeWorkflowTask: Task<Void, Never>?
    @ObservationIgnored private var monitoredModificationDates: [String: Date] = [:]

    var hasActiveWriteTask: Bool {
        activeTask != nil
            || isWorkflowRunning
            || isCleaningManagedData
            || isOnboardingMutating
            || terminalRunner.isRunning
            || terminalRunner.isWaitingForElevatedProcessExit
    }

    var isWaitingForElevatedProcessExit: Bool {
        terminalRunner.isWaitingForElevatedProcessExit
    }

    // MARK: - Initialization

    init(pathsOverride: AppPaths? = nil, isPreviewMode: Bool = false) {
        let env = ProcessInfo.processInfo.environment
        let uiTestMode = !isPreviewMode && env["CMDRACK_UI_TEST_MODE"] == "1"
        self.isUITestMode = uiTestMode
        self.isPreviewMode = isPreviewMode

        let resolvedPaths: AppPaths
        if let pathsOverride {
            resolvedPaths = pathsOverride
        } else if uiTestMode {
            let rootURL: URL
            if let customRoot = env["CMDRACK_UI_TEST_ROOT"], !customRoot.isEmpty {
                rootURL = URL(fileURLWithPath: customRoot, isDirectory: true)
            } else {
                rootURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cmdrack-ui-test-\(UUID().uuidString)", isDirectory: true)
            }
            resolvedPaths = AppPaths.isolated(root: rootURL, environment: env)
        } else {
            resolvedPaths = AppPaths.live(environment: env)
        }

        let logger = DiagnosticsLogger(processRole: .gui, category: "app-state", paths: resolvedPaths)
        let errorCenter = ErrorCenter(logger: logger)
        self.errorCenter = errorCenter

        let container = Self.buildServiceContainer(paths: resolvedPaths, logger: logger, errorCenter: errorCenter)
        self.paths = container.paths
        self.databaseManager = container.databaseManager
        self.stateStore = container.stateStore
        self.catalogStore = container.catalogStore
        self.planStore = container.planStore
        self.eventBus = container.eventBus
        self.engineCoordinator = container.engineCoordinator
        self.commandRunner = container.commandRunner
        self.httpFetcher = container.httpFetcher
        self.diagnosticsLogger = container.diagnosticsLogger
        self.environmentProbeService = container.environmentProbeService
        self.proxySyncService = container.proxySyncService
        self.runtimeGuardrail = container.runtimeGuardrail
        self.brewService = container.brewService
        self.vfoxService = container.vfoxService
        self.shellConfigStore = container.shellConfigStore
        self.quickLaunchEngine = container.quickLaunchEngine
        self.aiClientConfigAdapter = container.aiClientConfigAdapter
        self.terminalRunner = container.terminalRunner
        self.quickLauncherController = container.quickLauncherController
        self.onboardingCoordinator = container.onboardingCoordinator

        workspaceStores.attach(to: self)
        wireCoordinatorCallbacks()

        if uiTestMode || isPreviewMode {
            seedIsolatedFixtures(seedDefaultQuickLaunch: true)
        }

        loadPersistedPreferences()
        loadPersistedShellUIState()
        refreshSidebarBadges()
        monitoredModificationDates = captureMonitoredModificationDates()
    }

    static func preview() -> AppState {
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-preview-\(UUID().uuidString)", isDirectory: true)
        return AppState(pathsOverride: AppPaths.isolated(root: previewRoot), isPreviewMode: true)
    }

    // MARK: - Startup & Event Bus Wiring

    func startIfNeeded() async {
        guard !hasStarted else { return }
        hasStarted = true

        startEventListeners()
        refreshSidebarBadges()

        if !isPreviewMode {
            quickLauncherController.startMonitoringHotkey(enabled: isQuickLaunchEnabled)
        }

        if isUITestMode || isPreviewMode {
            let seededIndex = await quickLaunchEngine.currentIndex()
            quickLauncherController.updateIndex(seededIndex)
        } else {
            await quickLauncherController.refreshIndex(rescanApplications: true)
        }

        if !isPreviewMode {
            let shouldOnboard = await onboardingCoordinator.shouldPresentOnLaunch(isUITestMode: isUITestMode)
            if shouldOnboard {
                isOnboardingPresented = true
            }
        }

        if isUITestMode,
            let rawInitialURL = ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_INITIAL_URL"],
            let initialURL = URL(string: rawInitialURL)
        {
            handleIncomingURL(initialURL)
        }
    }

    func stopListeners() {
        eventBusTask?.cancel()
        eventBusTask = nil
        caskSyncTask?.cancel()
        caskSyncTask = nil
    }

    // MARK: - Preferences & Shell Actions

    func setViewMode(_ mode: UIViewMode) {
        guard viewMode != mode else { return }
        viewMode = mode
        do {
            try stateStore.setUIViewMode(mode)
            let bus = eventBus
            Task {
                await bus.publish(.preferencesChanged(viewMode: mode, timestamp: Date()))
            }
        } catch {
            errorCenter.present(error, context: "Save Interface Mode")
        }
    }

    func setQuickLaunchEnabled(_ enabled: Bool) {
        isQuickLaunchEnabled = enabled
        quickLauncherController.setHotkeyEnabled(enabled)
        do {
            try stateStore.setQuickLaunchEnabled(enabled)
        } catch {
            errorCenter.present(error, context: "Save Quick Launch Preference")
        }
    }

    func toggleQuickLauncher() {
        quickLauncherController.toggle()
    }

    func presentOnboarding() {
        isOnboardingPresented = true
    }

    func expandAndFocusTerminalDrawer() {
        isTerminalDrawerExpanded = true
        terminalRunner.focusTerminal()
    }

    func toggleTerminalDrawer() {
        isTerminalDrawerExpanded.toggle()
        if isTerminalDrawerExpanded {
            terminalRunner.focusTerminal()
        }
    }

    func toggleBrewInspector() {
        isBrewInspectorPresented.toggle()
        workspaceStores.brew.isInspectorPresented = isBrewInspectorPresented
    }

    /// Routes cross-module jumps through a single typed entry point so destination filters,
    /// queries, and selection focus survive module switches.
    func navigate(to intent: AppNavigationIntent) {
        switch intent {
        case .overview:
            selectedSection = .overview
        case let .brew(filter, query, selectToken):
            workspaceStores.brew.applyNavigationIntent(
                filter: filter,
                query: query,
                selectToken: selectToken
            )
            selectedSection = .brew
        case let .vfox(selectPlugin):
            workspaceStores.vfox.applyNavigationSelection(selectPlugin)
            selectedSection = .vfox
        case let .quickLaunch(filter):
            if let filter {
                workspaceStores.quickLaunch.originFilter = filter
            }
            selectedSection = .quickLaunch
        case let .terminal(focusSection):
            workspaceStores.terminal.requestedFocusSection = focusSection
            selectedSection = .terminal
        case .aiMCP:
            selectedSection = .aiMCP
        }
    }

    /// Refreshes lightweight sidebar badge counts from local SQLite snapshots without
    /// launching external subprocesses.
    func refreshSidebarBadges() {
        var next = sidebarBadges

        if let installed = try? catalogStore.listInstalledInventory() {
            next.outdatedBrewCount = installed.filter(\.outdated).count
        }

        let decoder = ActionPlan.makeJSONDecoder()
        var cachedDiagnosticWarning = false
        if let vulnsSnap = try? catalogStore.diagnosticSnapshot(for: .brewVulns),
            let report = try? decoder.decode(BrewVulnsReport.self, from: Data(vulnsSnap.payloadJSON.utf8)),
            !report.complete || report.highSeverityFixableCount > 0
        {
            cachedDiagnosticWarning = true
        }
        if !cachedDiagnosticWarning,
            let brewDocSnap = try? catalogStore.diagnosticSnapshot(for: .brewDoctor),
            let report = try? decoder.decode(BrewDoctorReport.self, from: Data(brewDocSnap.payloadJSON.utf8)),
            !report.ok
        {
            cachedDiagnosticWarning = true
        }
        if !cachedDiagnosticWarning,
            let vfoxDocSnap = try? catalogStore.diagnosticSnapshot(for: .vfoxDoctor),
            let report = try? decoder.decode(VfoxDoctorReport.self, from: Data(vfoxDocSnap.payloadJSON.utf8)),
            !report.ok
        {
            cachedDiagnosticWarning = true
        }
        if !isOnline {
            cachedDiagnosticWarning = true
        }
        next.hasOverviewWarning = cachedDiagnosticWarning || workspaceStores.loadedOverviewHasWarning

        sidebarBadges = next
    }

    func updateSidebarBadges(
        outdatedBrewCount: Int? = nil,
        hasOverviewWarning: Bool? = nil,
        hasPendingShellSync: Bool? = nil,
        hasMCPAttention: Bool? = nil
    ) {
        var next = sidebarBadges
        if let outdatedBrewCount {
            next.outdatedBrewCount = outdatedBrewCount
        }
        if let hasOverviewWarning {
            next.hasOverviewWarning = hasOverviewWarning
        }
        if let hasPendingShellSync {
            next.hasPendingShellSync = hasPendingShellSync
        }
        if let hasMCPAttention {
            next.hasMCPAttention = hasMCPAttention
        }
        sidebarBadges = next
    }

    func cancelActiveTask() async {
        activeWorkflowTask?.cancel()
        await terminalRunner.cancelActiveProcess()
    }

    func requestSearchFocus() {
        searchFocusTrigger &+= 1
    }

    func requestRefresh() {
        refreshTrigger &+= 1
    }

    // MARK: - Deep Link Routing (Single-Use Consumption + Live Plan Review)

    func handleIncomingURL(_ url: URL) {
        guard url.scheme == RackCoreInfo.urlScheme,
            url.host == "review-plan"
        else {
            return
        }

        let rawCandidate = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let correlationID = UUID()

        do {
            let consumedPlan = try planStore.consume(planID: rawCandidate)
            lastDeepLinkError = nil
            let presented = PresentedActionPlan(plan: consumedPlan)
            if pendingPlanReview == nil && !isWorkflowRunning {
                pendingPlanReview = presented
            } else {
                queuedPlanReviews.append(presented)
            }
            diagnosticsLogger.withCorrelationID(correlationID, category: "deep-link")
                .info(
                    "Consumed single-use ActionPlan \(consumedPlan.planID.uuidString.lowercased()) (\(consumedPlan.operations.count) ops)."
                )
        } catch {
            lastDeepLinkError = error.localizedDescription()
            errorCenter.present(error, context: "Deep Link Plan Review", correlationID: correlationID)
        }
    }

    func dismissPlanReview(id: UUID) {
        if pendingPlanReview?.id == id {
            pendingPlanReview = nil
        }
        promoteNextQueuedPlanIfIdle()
    }

    func executeApprovedPlan(
        _ presentedPlan: PresentedActionPlan,
        approvedOperations: [ApprovedPlanOperation]
    ) {
        guard !isWorkflowRunning, !isCleaningManagedData, !isOnboardingMutating else {
            let busyTask = activeTask?.title ?? activePlanExecution?.currentStepDescription ?? "Active task"
            errorCenter.present(
                .engineBusy(engine: "cmdrack", activeTask: busyTask),
                context: "Execute Reviewed ActionPlan"
            )
            return
        }

        if pendingPlanReview?.id == presentedPlan.id {
            pendingPlanReview = nil
        }
        expandAndFocusTerminalDrawer()

        let unfinishedOperations = approvedOperations.filter {
            !presentedPlan.completedOperationIndices.contains($0.index)
        }
        guard !unfinishedOperations.isEmpty else {
            promoteNextQueuedPlanIfIdle()
            return
        }

        isWorkflowRunning = true
        let totalOps = presentedPlan.plan.operations.count
        activeWorkflowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var completedIndices = presentedPlan.completedOperationIndices
            var inventoryRefreshFailures: [(target: String, error: RackError?)] = []
            var wasCancelled = false

            defer {
                self.activeWorkflowTask = nil
                self.activePlanExecution = nil
                self.isWorkflowRunning = false
            }

            do {
                for item in unfinishedOperations {
                    if Task.isCancelled {
                        wasCancelled = true
                        break
                    }

                    let stepDescription = String(
                        localized: "plan.review.executing_item",
                        defaultValue:
                            "Executing \(item.operation.engine.rawValue) \(item.operation.action.rawValue) \(item.operation.target)…"
                    )
                    self.activePlanExecution = ActivePlanExecutionStatus(
                        planID: presentedPlan.id,
                        completedCount: completedIndices.count,
                        totalCount: totalOps,
                        currentStepDescription: stepDescription
                    )

                    switch item.operation.engine {
                    case .brew:
                        guard let brewPlan = item.brewPlan else { continue }
                        let result = try await self.brewService.execute(
                            plan: brewPlan,
                            interactiveRunner: self.terminalRunner
                        )
                        if result.wasCancelled {
                            wasCancelled = true
                            break
                        }
                        completedIndices.insert(item.index)
                        if !result.inventoryRefreshSucceeded {
                            inventoryRefreshFailures.append((item.operation.target, result.inventoryRefreshError))
                        }

                    case .vfox:
                        let version = item.operation.version ?? "latest"
                        switch item.operation.action {
                        case .install, .upgrade:
                            let result = try await self.vfoxService.installVersion(
                                plugin: item.operation.target,
                                version: version,
                                setGlobalIfFirst: true,
                                interactiveRunner: self.terminalRunner
                            )
                            if result.wasCancelled {
                                wasCancelled = true
                                break
                            }
                            completedIndices.insert(item.index)
                        case .switchSDK:
                            if let projectPath = item.operation.projectPath {
                                try await self.vfoxService.useProjectVersion(
                                    plugin: item.operation.target,
                                    version: version,
                                    projectDirectory: URL(fileURLWithPath: projectPath, isDirectory: true)
                                )
                            } else {
                                try await self.vfoxService.useGlobalVersion(
                                    plugin: item.operation.target,
                                    version: version
                                )
                            }
                            completedIndices.insert(item.index)
                        case .uninstall:
                            guard
                                let concreteVersion = item.operation.version?.trimmingCharacters(
                                    in: .whitespacesAndNewlines),
                                !concreteVersion.isEmpty,
                                concreteVersion.lowercased() != "latest"
                            else {
                                throw RackError.commandFailed(
                                    command: "vfox uninstall \(item.operation.target)",
                                    exitCode: CLIExitCode.validationError.rawValue,
                                    stderrSummary:
                                        "vfox uninstall requires an explicit concrete version (cannot be omitted or 'latest')."
                                )
                            }
                            try await self.vfoxService.uninstallVersion(
                                plugin: item.operation.target,
                                version: concreteVersion
                            )
                            completedIndices.insert(item.index)
                        }
                    }

                    if wasCancelled {
                        break
                    }
                }

                if !inventoryRefreshFailures.isEmpty {
                    let targets = inventoryRefreshFailures.map(\.target).joined(separator: ", ")
                    let detail =
                        inventoryRefreshFailures.first?.error?.localizedDescription()
                        ?? String(
                            localized: "plan.review.inventory_refresh_fallback_detail",
                            defaultValue: "Unable to read updated Homebrew inventory."
                        )
                    let warningMessage = String(
                        localized: "plan.review.inventory_refresh_warning",
                        defaultValue:
                            "Package changes succeeded for \(targets), but refreshing the local Homebrew inventory failed (\(detail)). Retry to refresh inventory only without re-running installation."
                    )
                    let warningError = RackError.databaseError(detail: warningMessage)
                    self.errorCenter.present(
                        warningError,
                        context: "Refresh Homebrew Inventory After ActionPlan",
                        retryAction: { [weak self] in
                            await self?.retryBrewInventoryRefreshOnly()
                        }
                    )
                }

                self.promoteNextQueuedPlanIfIdle()
            } catch {
                if Task.isCancelled {
                    self.promoteNextQueuedPlanIfIdle()
                    return
                }
                if let rackError = error as? RackError, BrewService.isSelfUpgradeBlockedError(rackError) {
                    self.presentSelfUpgradeGuard(command: BrewService.selfUpgradeTerminalCommand)
                    self.promoteNextQueuedPlanIfIdle()
                    return
                }
                let retryPlan = PresentedActionPlan(
                    plan: presentedPlan.plan,
                    completedOperationIndices: completedIndices
                )
                self.errorCenter.present(
                    error: error,
                    context: "Execute Reviewed ActionPlan",
                    retryAction: { [weak self] in
                        self?.presentPlanForRetry(retryPlan)
                    }
                )
            }
        }
    }

    func handlePlanSheetDismissed() {
        promoteNextQueuedPlanIfIdle()
    }

    func presentSelfUpgradeGuard(command: String = BrewService.selfUpgradeTerminalCommand) {
        pendingSelfUpgradeCommand = command
        isSelfUpgradeAlertPresented = true
    }

    func copySelfUpgradeCommand(andQuit: Bool) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(pendingSelfUpgradeCommand, forType: .string)
        isSelfUpgradeAlertPresented = false
        if andQuit {
            NSApplication.shared.terminate(nil)
        }
    }

    private func presentPlanForRetry(_ plan: PresentedActionPlan) {
        if let current = pendingPlanReview, current.id != plan.id {
            queuedPlanReviews.insert(current, at: 0)
        }
        pendingPlanReview = plan
    }

    private func promoteNextQueuedPlanIfIdle() {
        guard pendingPlanReview == nil, !isWorkflowRunning, !queuedPlanReviews.isEmpty else {
            return
        }
        pendingPlanReview = queuedPlanReviews.removeFirst()
    }

    private func retryBrewInventoryRefreshOnly() async {
        do {
            _ = try await brewService.refreshInstalledInventory()
            foregroundRefreshToken &+= 1
        } catch {
            errorCenter.present(
                error,
                context: "Refresh Homebrew Inventory",
                retryAction: { [weak self] in
                    await self?.retryBrewInventoryRefreshOnly()
                }
            )
        }
    }

    // MARK: - Foreground Activation Lightweight mtime Refresh

    func handleAppDidBecomeActive() {
        guard !isPreviewMode else { return }

        let currentDates = captureMonitoredModificationDates()
        let changedPaths = Self.changedMonitoredPaths(
            previous: monitoredModificationDates,
            current: currentDates
        )
        monitoredModificationDates = currentDates

        guard !changedPaths.isEmpty else {
            return
        }

        lastExternalChangeTimestamp = Date()
        workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
        refreshSidebarBadges()
        foregroundRefreshToken &+= 1
        diagnosticsLogger.info("Detected \(changedPaths.count) external config/inventory path change(s) on activation.")

        let cellarPrefix = paths.homebrewCellarURL.path + "/"
        let caskroomPrefix = paths.homebrewCaskroomURL.path + "/"
        let brewInventoryChanged = changedPaths.contains { path in
            path == paths.homebrewCellarURL.path
                || path == paths.homebrewCaskroomURL.path
                || path.hasPrefix(cellarPrefix)
                || path.hasPrefix(caskroomPrefix)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.isUITestMode {
                await self.quickLauncherController.refreshIndex(rescanApplications: true)
                if brewInventoryChanged, !self.hasActiveWriteTask {
                    _ = try? await self.brewService.refreshInstalledInventory()
                }
            }
        }
    }

    // MARK: - Managed Data Cleanup

    func cleanManagedData(
        preserveBackups: Bool,
        removeShellFence: Bool,
        allowShellSymlinkTargetWrite: Bool,
        unregisterClaudeDesktop: Bool
    ) async throws(RackError) -> ManagedDataCleanupReport {
        guard !isCleaningManagedData, !isOnboardingMutating, !hasActiveWriteTask else {
            let busyTask =
                activeTask?.title ?? activePlanExecution?.currentStepDescription ?? "Onboarding or active task"
            throw .engineBusy(engine: "cmdrack", activeTask: busyTask)
        }

        isCleaningManagedData = true
        defer { isCleaningManagedData = false }

        stopListeners()
        workspaceStores.stopAll()
        quickLauncherController.hide()

        let shellStore = shellConfigStore
        let options = ManagedDataCleanupOptions(preserveBackups: preserveBackups)
        let removeFenceClosure: (@Sendable () async throws(RackError) -> Bool)? =
            removeShellFence
            ? { @Sendable () async throws(RackError) in
                let result = try await shellStore.removeManagedFenceFromZshrc(
                    allowSymlinkTargetWrite: allowShellSymlinkTargetWrite
                )
                return result.changed
            }
            : nil

        do {
            let report = try await environmentProbeService.cleanManagedData(
                databaseManager: databaseManager,
                options: options,
                removeShellFencedBlock: removeFenceClosure
            )

            if unregisterClaudeDesktop {
                _ = try aiClientConfigAdapter.unregisterClaudeDesktop()
            }

            await rebuildLiveServicesAfterCleanup()
            return report
        } catch {
            // Always restore usable databases, listeners, and global hotkey even if cleanup
            // failed partway (for example, symlinked .zshrc refusal after closing SQLite pools).
            await rebuildLiveServicesAfterCleanup()
            throw error
        }
    }

    private func rebuildLiveServicesAfterCleanup() async {
        quickLauncherController.teardown()
        let container = Self.buildServiceContainer(paths: paths, logger: diagnosticsLogger, errorCenter: errorCenter)
        applyServiceContainer(container)
        wireCoordinatorCallbacks()
        loadPersistedPreferences()
        startEventListeners()
        await workspaceStores.resetAndRebind(to: self)
        refreshSidebarBadges()
        if !isPreviewMode {
            quickLauncherController.startMonitoringHotkey(enabled: isQuickLaunchEnabled)
        }
        if isUITestMode || isPreviewMode {
            let seededIndex = await quickLaunchEngine.currentIndex()
            quickLauncherController.updateIndex(seededIndex)
        } else {
            await quickLauncherController.refreshIndex(rescanApplications: true)
        }
        monitoredModificationDates = captureMonitoredModificationDates()
        foregroundRefreshToken &+= 1
    }

    // MARK: - Private Service Graph Construction

    private struct ServiceContainer {
        let paths: AppPaths
        let databaseManager: DatabaseManager
        let stateStore: StateStore
        let catalogStore: CatalogStore
        let planStore: PlanStore
        let eventBus: RackEventBus
        let engineCoordinator: EngineCoordinator
        let commandRunner: StructuredPipeRunner
        let httpFetcher: EphemeralHTTPFetcher
        let diagnosticsLogger: DiagnosticsLogger
        let environmentProbeService: EnvironmentProbeService
        let proxySyncService: ProxySyncService
        let runtimeGuardrail: RuntimeGuardrail
        let brewService: BrewService
        let vfoxService: VfoxService
        let shellConfigStore: ShellConfigStore
        let quickLaunchEngine: QuickLaunchEngine
        let aiClientConfigAdapter: AIClientConfigAdapter
        let terminalRunner: SwiftTermProcessRunner
        let quickLauncherController: QuickLauncherPanelController
        let onboardingCoordinator: OnboardingCoordinator
    }

    private static func buildServiceContainer(
        paths: AppPaths,
        logger: DiagnosticsLogger,
        errorCenter: ErrorCenter
    ) -> ServiceContainer {
        let dbManager: DatabaseManager
        do {
            dbManager = try DatabaseManager(paths: paths, readonly: false)
        } catch {
            errorCenter.present(error, context: "Initialize Local Databases")
            let fallbackRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("cmdrack-recovery-\(UUID().uuidString)", isDirectory: true)
            let fallbackPaths = AppPaths.isolated(root: fallbackRoot)
            do {
                dbManager = try DatabaseManager(paths: fallbackPaths, readonly: false)
            } catch {
                preconditionFailure("Unable to initialize fallback database manager: \(error)")
            }
        }

        let stateStore = StateStore(databaseManager: dbManager)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let planStore = PlanStore(paths: paths)
        let eventBus = RackEventBus()
        let engineCoordinator = EngineCoordinator(eventBus: eventBus)
        let commandRunner = StructuredPipeRunner(processRole: .gui, paths: paths)
        let proxySyncService = ProxySyncService(
            paths: paths,
            commandRunner: commandRunner,
            stateStore: stateStore,
            eventBus: eventBus
        )
        let httpFetcher = EphemeralHTTPFetcher(
            defaultProxyProvider: {
                try? proxySyncService.currentEffectiveProxyConfig()
            }
        )
        let environmentProbeService = EnvironmentProbeService(
            paths: paths,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            eventBus: eventBus
        )
        let runtimeGuardrail = RuntimeGuardrail(catalogStore: catalogStore)
        let brewService = BrewService(
            paths: paths,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxySyncService,
            runtimeGuardrail: runtimeGuardrail,
            engineCoordinator: engineCoordinator,
            eventBus: eventBus
        )
        let vfoxService = VfoxService(
            paths: paths,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxySyncService,
            engineCoordinator: engineCoordinator,
            eventBus: eventBus
        )
        let shellConfigStore = ShellConfigStore(
            paths: paths,
            commandRunner: commandRunner,
            eventBus: eventBus,
            stateStore: stateStore
        )
        let quickLaunchEngine = QuickLaunchEngine(
            paths: paths,
            stateStore: stateStore,
            catalogStore: catalogStore,
            shellConfigStore: shellConfigStore
        )
        let aiClientConfigAdapter = AIClientConfigAdapter(paths: paths)

        let terminalRunner = SwiftTermProcessRunner(paths: paths, logger: logger)
        let quickLauncherController = QuickLauncherPanelController(
            engine: quickLaunchEngine,
            logger: logger,
            onLaunchError: { error in
                errorCenter.present(error: error, context: "Quick Launcher")
            }
        )
        let onboardingCoordinator = OnboardingCoordinator(
            paths: paths,
            environmentProbeService: environmentProbeService,
            proxySyncService: proxySyncService,
            brewService: brewService,
            vfoxService: vfoxService,
            shellConfigStore: shellConfigStore,
            stateStore: stateStore,
            httpFetcher: httpFetcher,
            commandRunner: commandRunner,
            interactiveRunner: terminalRunner,
            errorCenter: errorCenter,
            logger: logger,
            onComplete: {},
            onExpandTerminalDrawer: {}
        )

        return ServiceContainer(
            paths: paths,
            databaseManager: dbManager,
            stateStore: stateStore,
            catalogStore: catalogStore,
            planStore: planStore,
            eventBus: eventBus,
            engineCoordinator: engineCoordinator,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            diagnosticsLogger: logger,
            environmentProbeService: environmentProbeService,
            proxySyncService: proxySyncService,
            runtimeGuardrail: runtimeGuardrail,
            brewService: brewService,
            vfoxService: vfoxService,
            shellConfigStore: shellConfigStore,
            quickLaunchEngine: quickLaunchEngine,
            aiClientConfigAdapter: aiClientConfigAdapter,
            terminalRunner: terminalRunner,
            quickLauncherController: quickLauncherController,
            onboardingCoordinator: onboardingCoordinator
        )
    }

    private func applyServiceContainer(_ container: ServiceContainer) {
        paths = container.paths
        databaseManager = container.databaseManager
        stateStore = container.stateStore
        catalogStore = container.catalogStore
        planStore = container.planStore
        eventBus = container.eventBus
        engineCoordinator = container.engineCoordinator
        commandRunner = container.commandRunner
        httpFetcher = container.httpFetcher
        diagnosticsLogger = container.diagnosticsLogger
        environmentProbeService = container.environmentProbeService
        proxySyncService = container.proxySyncService
        runtimeGuardrail = container.runtimeGuardrail
        brewService = container.brewService
        vfoxService = container.vfoxService
        shellConfigStore = container.shellConfigStore
        quickLaunchEngine = container.quickLaunchEngine
        aiClientConfigAdapter = container.aiClientConfigAdapter
        terminalRunner = container.terminalRunner
        quickLauncherController = container.quickLauncherController
        onboardingCoordinator = container.onboardingCoordinator
    }

    private func wireCoordinatorCallbacks() {
        terminalRunner.onRequestDrawerExpandAndFocus = { [weak self] in
            self?.expandAndFocusTerminalDrawer()
        }

        onboardingCoordinator = OnboardingCoordinator(
            paths: paths,
            environmentProbeService: environmentProbeService,
            proxySyncService: proxySyncService,
            brewService: brewService,
            vfoxService: vfoxService,
            shellConfigStore: shellConfigStore,
            stateStore: stateStore,
            httpFetcher: httpFetcher,
            commandRunner: commandRunner,
            interactiveRunner: terminalRunner,
            errorCenter: errorCenter,
            logger: diagnosticsLogger,
            onComplete: { [weak self] in
                self?.isOnboardingPresented = false
            },
            onExpandTerminalDrawer: { [weak self] in
                self?.expandAndFocusTerminalDrawer()
            },
            canStartMutation: { [weak self] in
                guard let self else { return false }
                return !self.isCleaningManagedData && !self.isWorkflowRunning
            },
            onMutationStateChanged: { [weak self] active in
                self?.isOnboardingMutating = active
            }
        )
    }

    private func loadPersistedPreferences() {
        viewMode = (try? stateStore.uiViewMode()) ?? .recommended
        isQuickLaunchEnabled = (try? stateStore.isQuickLaunchEnabled()) ?? true
    }

    private func loadPersistedShellUIState() {
        guard !isUITestMode, !isPreviewMode else { return }

        isRestoringShellState = true
        defer { isRestoringShellState = false }

        let defaults = UserDefaults.standard
        if let rawSection = defaults.string(forKey: ShellPersistenceKey.selectedSection),
            let restoredSection = SidebarSection(rawValue: rawSection)
        {
            selectedSection = restoredSection
        }

        if defaults.object(forKey: ShellPersistenceKey.brewInspectorPresented) != nil {
            isBrewInspectorPresented = defaults.bool(forKey: ShellPersistenceKey.brewInspectorPresented)
        }

        if defaults.object(forKey: ShellPersistenceKey.terminalDrawerHeight) != nil {
            let storedHeight = defaults.double(forKey: ShellPersistenceKey.terminalDrawerHeight)
            if storedHeight > 0 {
                terminalDrawerHeight = min(
                    max(storedHeight, Self.minTerminalDrawerHeight),
                    Self.maxTerminalDrawerHeight
                )
            }
        }
    }

    private func persistShellUIStateIfAllowed(key: String, value: Any) {
        guard !isUITestMode, !isPreviewMode, !isRestoringShellState else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    private func startEventListeners() {
        stopListeners()

        let bus = eventBus
        eventBusTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleDomainEvent(event)
            }
        }
    }

    private func handleDomainEvent(_ event: RackDomainEvent) {
        switch event {
        case let .activeTaskChanged(snapshot):
            activeTask = snapshot
            if snapshot?.requiresElevation == true {
                expandAndFocusTerminalDrawer()
            }
        case let .networkStatusChanged(online, _):
            isOnline = online
            refreshSidebarBadges()
        case let .preferencesChanged(mode, _):
            viewMode = mode
        case let .caskInventoryChanged(payload):
            refreshSidebarBadges()
            let previousSync = caskSyncTask
            let engine = quickLaunchEngine
            caskSyncTask = Task { @MainActor [weak self] in
                await previousSync?.value
                guard !Task.isCancelled, let self else { return }
                _ = try? await engine.handleCaskInventoryChanged(payload, syncShellConfig: true)
                guard !Task.isCancelled else { return }
                await self.quickLauncherController.refreshIndex(rescanApplications: false)
            }
        case .brewInventoryChanged, .vfoxInventoryChanged, .catalogUpdated,
            .diagnosticsUpdated, .shellConfigChanged:
            refreshSidebarBadges()
        case .proxyConfigChanged:
            break
        }
    }

    // MARK: - Foreground mtime Snapshot Helpers

    private func captureMonitoredModificationDates() -> [String: Date] {
        let vfoxHomeCacheURL = paths.vfoxPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        let vfoxDefaultCacheURL = paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true)
        let vfoxLegacyCacheURL = paths.vfoxLegacyPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        let vfoxDefaultSDKsURL = paths.vfoxSDKsDirURL(configuredSDKPath: nil)

        let monitoredURLs: [URL] = [
            paths.homebrewCellarURL,
            paths.homebrewCaskroomURL,
            paths.authoritativeBrewEnvURL,
            paths.vfoxConfigRootDirURL,
            paths.vfoxConfigFileURL,
            paths.vfoxConfigRootDirURL.appendingPathComponent(".tool-versions", isDirectory: false),
            paths.homeDirectoryURL.appendingPathComponent(".tool-versions", isDirectory: false),
            paths.vfoxPluginsDirURL,
            paths.vfoxLegacyPluginsDirURL,
            vfoxHomeCacheURL,
            vfoxDefaultCacheURL,
            vfoxLegacyCacheURL,
            vfoxDefaultSDKsURL,
            paths.targetZshrcURL,
            paths.mcpLogFileURL,
            paths.claudeDesktopConfigURL,
            paths.defaultApplicationsDirectoryURL,
            paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true),
        ]

        var result: [String: Date] = [:]
        result.reserveCapacity(monitoredURLs.count + 96)
        for url in monitoredURLs {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                let modified = values.contentModificationDate
            {
                result[url.path] = modified
            }
        }

        // Also capture immediate subdirectories under Homebrew Cellar/Caskroom and vfox SDK/cache
        // roots so external installs or upgrades of existing formulae/casks/SDK plugins (which
        // mutate `<root>/<name>` without touching `<root>`) trigger an automatic refresh on activation.
        var nestedRoots: [URL] = []
        var seenNestedPaths: Set<String> = []
        for candidate in [
            paths.homebrewCellarURL,
            paths.homebrewCaskroomURL,
            vfoxHomeCacheURL,
            vfoxDefaultCacheURL,
            vfoxLegacyCacheURL,
            vfoxDefaultSDKsURL,
        ] {
            let standardizedPath = candidate.standardizedFileURL.path
            if seenNestedPaths.insert(standardizedPath).inserted {
                nestedRoots.append(candidate)
            }
        }

        for nestedRoot in nestedRoots {
            guard
                let children = try? FileManager.default.contentsOfDirectory(
                    at: nestedRoot,
                    includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }
            for child in children.prefix(2_000) {
                if let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                    values.isDirectory == true,
                    let modified = values.contentModificationDate
                {
                    result[child.path] = modified
                }
            }
        }
        return result
    }

    private static func changedMonitoredPaths(
        previous: [String: Date],
        current: [String: Date]
    ) -> Set<String> {
        var changed: Set<String> = []
        let allKeys = Set(previous.keys).union(current.keys)
        for key in allKeys where previous[key] != current[key] {
            changed.insert(key)
        }
        return changed
    }

    // MARK: - Isolated UI Test & Preview Fixture Seeding

    private func seedIsolatedFixtures(seedDefaultQuickLaunch: Bool) {
        let now = Date()
        let showOnboarding = ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SHOW_ONBOARDING"] == "1"
        try? stateStore.setOnboardingCompleted(!showOnboarding, updatedAt: now)
        try? stateStore.setUIViewMode(.recommended, updatedAt: now)

        let formulae: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .formula,
                token: "jq",
                desc: "Lightweight and flexible command-line JSON processor",
                version: "1.7.1"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "ripgrep",
                aliasesText: "rg",
                desc: "Search tool like grep and The Silver Searcher",
                version: "14.1.1"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "node",
                desc: "Open-source, cross-platform JavaScript runtime environment",
                version: "22.14.0",
                runtimeOwner: "vfox"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "python@3.13",
                desc: "Interpreted, interactive, object-oriented programming language",
                version: "3.13.2",
                runtimeOwner: "vfox"
            ),
        ]
        let casks: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .cask,
                token: "coteditor",
                displayName: "CotEditor",
                desc: "Plain-text editor for web pages, program source codes and more",
                version: "5.1.0",
                tap: "homebrew/cask"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "ghostty",
                displayName: "Ghostty",
                desc: "Terminal emulator that uses platform-native UI and GPU acceleration",
                version: "1.1.0",
                tap: "homebrew/cask"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "docker",
                displayName: "Docker Desktop",
                desc: "App to build and share containerised applications and microservices",
                version: "4.38.0",
                tap: "homebrew/cask",
                hasPkgArtifact: true
            ),
        ]
        _ = try? catalogStore.replaceBrewCatalog(kind: .formula, records: formulae)
        _ = try? catalogStore.replaceBrewCatalog(kind: .cask, records: casks)

        try? catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .formula,
                token: "jq",
                tap: "homebrew/core",
                installedVersion: "1.7.1",
                installedOnRequest: true
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.1.0",
                autoUpdates: true,
                appPaths: ["/Applications/CotEditor.app"]
            ),
        ])

        try? catalogStore.replaceVfoxPlugins([
            VfoxPluginRecord(
                name: "nodejs",
                description: "Node.js runtime plugin",
                homepage: "https://nodejs.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "python",
                description: "Python runtime plugin",
                homepage: "https://python.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "golang",
                description: "Go runtime plugin",
                homepage: "https://go.dev",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
        ])

        let ceAlias = LaunchAlias(
            alias: "ce",
            targetPath: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            caskToken: "coteditor",
            origin: .autoCask,
            createdAt: now,
            updatedAt: now
        )
        try? stateStore.upsertLaunchAlias(ceAlias)
        try? stateStore.upsertShellEntry(
            ShellEntry(kind: .env, name: "APP_ENV", value: "dev", sortOrder: 0)
        )
        try? stateStore.upsertShellEntry(
            ShellEntry(kind: .alias, name: "ll", value: "eza -la --git", sortOrder: 1)
        )

        if seedDefaultQuickLaunch {
            let sampleApps = [
                InstalledAppRecord(
                    name: "CotEditor",
                    path: "/Applications/CotEditor.app",
                    bundleID: "com.coteditor.CotEditor",
                    version: "5.1.0"
                ),
                InstalledAppRecord(
                    name: "Ghostty",
                    path: "/Applications/Ghostty.app",
                    bundleID: "com.mitchellh.ghostty",
                    version: "1.1.0"
                ),
            ]
            let engine = quickLaunchEngine
            Task {
                await engine.loadIndex(apps: sampleApps, aliases: [ceAlias])
            }
            quickLauncherController.updateIndex(QuickLaunchIndex(apps: sampleApps, aliases: [ceAlias]))
        }

        if let rawPlanID = ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SEED_PLAN_ID"],
            let seededUUID = UUID(uuidString: rawPlanID)
        {
            let seededPlan = ActionPlan(
                planID: seededUUID,
                createdAt: now,
                source: .mcp,
                operations: [
                    PlanOperation(engine: .brew, action: .install, target: "jq"),
                    PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
                ]
            )
            _ = try? planStore.save(seededPlan, now: now)
        }
    }
}

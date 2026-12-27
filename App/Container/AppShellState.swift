import AppKit
import Foundation
import Observation
import RackCore

/// Tier 2 `@Observable @MainActor` UI shell state owning routing, badges, modal presentation,
/// drawer geometry, and settled subtitle strings without observing high-frequency child queries.
@Observable
@MainActor
final class AppShellState {
    enum ShellPersistenceKey {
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
    var terminalDrawerHeight: Double = AppShellState.defaultTerminalDrawerHeight {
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
    var pendingSelfUpgradeCommand = BrewService.selfUpgradeTerminalCommand
    var queuedPlanReviews: [PresentedActionPlan] = []
    var activePlanExecution: ActivePlanExecutionStatus?
    var isWorkflowRunning = false
    var isCleaningManagedData = false
    var isOnboardingMutating = false
    var lastDeepLinkError: String?
    var searchFocusTrigger = 0
    var refreshTrigger = 0
    var foregroundRefreshToken = 0
    var lastExternalChangeTimestamp: Date?
    var sidebarBadges = SidebarBadgesSnapshot()
    var settledSectionSubtitles: [SidebarSection: String] = [:]

    // MARK: - Hoisted Per-Module Workspace Stores & Non-Observable DI Container

    let workspaceStores = WorkspaceStores()
    let errorCenter: ErrorCenter
    @ObservationIgnored var runtime: RackRuntimeContainer
    let drawerStore = TerminalDrawerStore()
    var onboardingCoordinator: OnboardingCoordinator

    // MARK: - Lifecycle Tracking

    @ObservationIgnored var hasStarted = false
    @ObservationIgnored var isRestoringShellState = false
    @ObservationIgnored var eventBusTask: Task<Void, Never>?
    @ObservationIgnored var rackEventTask: Task<Void, Never>?
    @ObservationIgnored var caskSyncTask: Task<Void, Never>?
    @ObservationIgnored var activeWorkflowTask: Task<Void, Never>?
    @ObservationIgnored var workspaceObservers: [any NSObjectProtocol] = []

    // MARK: - Forwarding Accessors to Tier 1 Container

    var paths: AppPaths { runtime.paths }
    var databaseManager: DatabaseManager { runtime.databaseManager }
    var stateStore: StateStore { runtime.stateStore }
    var catalogStore: CatalogStore { runtime.catalogStore }
    var planStore: PlanStore { runtime.planStore }
    var eventBus: RackEventBus { runtime.eventBus }
    var fileSystemWatcher: FileSystemWatcher { runtime.fileSystemWatcher }
    var engineCoordinator: EngineCoordinator { runtime.engineCoordinator }
    var commandRunner: StructuredPipeRunner { runtime.commandRunner }
    var httpFetcher: EphemeralHTTPFetcher { runtime.httpFetcher }
    var diagnosticsLogger: DiagnosticsLogger { runtime.diagnosticsLogger }
    var environmentProbeService: EnvironmentProbeService { runtime.environmentProbeService }
    var proxySyncService: ProxySyncService { runtime.proxySyncService }
    var runtimeGuardrail: RuntimeGuardrail { runtime.runtimeGuardrail }
    var brewService: BrewService { runtime.brewService }
    var vfoxService: VfoxService { runtime.vfoxService }
    var shellConfigStore: ShellConfigStore { runtime.shellConfigStore }
    var quickLaunchEngine: QuickLaunchEngine { runtime.quickLaunchEngine }
    var aiClientConfigAdapter: AIClientConfigAdapter { runtime.aiClientConfigAdapter }
    var onboardingBootstrapUseCase: OnboardingBootstrapUseCase { runtime.onboardingBootstrapUseCase }
    var actionPlanWorkflowUseCase: ActionPlanWorkflowUseCase { runtime.actionPlanWorkflowUseCase }
    var workspaceSnapshotCoordinator: WorkspaceSnapshotCoordinator { runtime.workspaceSnapshotCoordinator }
    var startupJanitorUseCase: StartupJanitorUseCase { runtime.startupJanitorUseCase }
    var terminalRunner: SwiftTermProcessRunner { runtime.terminalRunner }
    var terminalSessionManager: TerminalSessionManager { runtime.terminalSessionManager }
    var quickLauncherController: QuickLauncherPanelController { runtime.quickLauncherController }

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
        let container = RackRuntimeContainer.build(paths: resolvedPaths, logger: logger, errorCenter: errorCenter)
        self.runtime = container
        self.onboardingCoordinator = OnboardingCoordinator(
            paths: container.paths,
            environmentProbeService: container.environmentProbeService,
            proxySyncService: container.proxySyncService,
            brewService: container.brewService,
            vfoxService: container.vfoxService,
            shellConfigStore: container.shellConfigStore,
            stateStore: container.stateStore,
            httpFetcher: container.httpFetcher,
            commandRunner: container.commandRunner,
            interactiveRunner: container.terminalRunner,
            errorCenter: errorCenter,
            logger: logger,
            onComplete: {},
            onExpandTerminalDrawer: {}
        )

        workspaceStores.attach(to: self)
        wireCoordinatorCallbacks()

        if uiTestMode || isPreviewMode {
            seedIsolatedFixtures(seedDefaultQuickLaunch: true)
        }

        loadPersistedPreferences()
        loadPersistedShellUIState()
        refreshSidebarBadges()
    }

    static func preview() -> AppShellState {
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-preview-\(UUID().uuidString)", isDirectory: true)
        return AppShellState(pathsOverride: AppPaths.isolated(root: previewRoot), isPreviewMode: true)
    }

    // MARK: - Startup & Shell Actions

    func startIfNeeded() async {
        guard !hasStarted else { return }
        hasStarted = true

        startEventListeners()
        refreshSidebarBadges()

        if !isPreviewMode && !isUITestMode {
            let janitor = startupJanitorUseCase
            let logger = diagnosticsLogger
            Task.detached(priority: .utility) {
                if let report = try? janitor.run(isIdle: true) {
                    logger.info(
                        "Startup janitor purged \(report.purgedSessionDirs) sessions, \(report.purgedExpiredPlans) plans, \(report.purgedStaleTempFiles) temp artifacts."
                    )
                }
            }
        }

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

    func toggleQuickLauncher() { quickLauncherController.toggle() }
    func presentOnboarding() { isOnboardingPresented = true }

    func expandAndFocusTerminalDrawer() {
        isTerminalDrawerExpanded = true
        drawerStore.isExpanded = true
        terminalSessionManager.focusActiveTerminal()
    }

    func toggleTerminalDrawer() {
        isTerminalDrawerExpanded.toggle()
        drawerStore.isExpanded = isTerminalDrawerExpanded
        if isTerminalDrawerExpanded { terminalSessionManager.focusActiveTerminal() }
    }

    func toggleBrewInspector() {
        isBrewInspectorPresented.toggle()
        workspaceStores.brew.isInspectorPresented = isBrewInspectorPresented
    }

    func navigate(to intent: AppNavigationIntent) {
        switch intent {
        case .overview:
            selectedSection = .overview
        case let .brew(filter, query, selectToken):
            workspaceStores.brew.applyNavigationIntent(filter: filter, query: query, selectToken: selectToken)
            selectedSection = .brew
        case let .vfox(selectPlugin):
            workspaceStores.vfox.applyNavigationSelection(selectPlugin)
            selectedSection = .vfox
        case let .quickLaunch(filter):
            if let filter { workspaceStores.quickLaunch.originFilter = filter }
            selectedSection = .quickLaunch
        case let .terminal(focusSection):
            workspaceStores.terminal.requestedFocusSection = focusSection
            selectedSection = .terminal
        case .aiMCP:
            selectedSection = .aiMCP
        }
    }

    func updateSettledSubtitle(_ subtitle: String, for section: SidebarSection) {
        if settledSectionSubtitles[section] != subtitle {
            settledSectionSubtitles[section] = subtitle
        }
    }

    func cancelActiveTask() async {
        activeWorkflowTask?.cancel()
        await terminalRunner.cancelActiveProcess()
    }

    func requestSearchFocus() { searchFocusTrigger &+= 1 }
    func requestRefresh() { refreshTrigger &+= 1 }
}

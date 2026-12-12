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
}

struct PresentedActionPlan: Identifiable, Sendable, Equatable {
    var id: UUID { plan.planID }
    let plan: ActionPlan
}

/// Global L4 application shell state and shared `RackCore` service container.
///
/// Module-specific lists and search queries belong in dedicated per-module `@Observable @MainActor`
/// Stores (PR 4.2 / PR 4.3); `AppState` owns only cross-cutting shell state, deep-link routing,
/// lightweight foreground `mtime` refresh detection, and shared headless services.
@Observable
@MainActor
final class AppState {
    // MARK: - Global Shell State

    let isUITestMode: Bool
    let isPreviewMode: Bool

    var selectedSection: SidebarSection = .overview
    var viewMode: UIViewMode = .recommended
    var isQuickLaunchEnabled = true
    var isOnline = true
    var activeTask: ActiveTaskSnapshot?
    var isTerminalDrawerExpanded = false
    var isOnboardingPresented = false
    var pendingPlanReview: PresentedActionPlan?
    var lastDeepLinkError: String?
    private(set) var searchFocusTrigger = 0
    private(set) var refreshTrigger = 0
    private(set) var foregroundRefreshToken = 0
    private(set) var lastExternalChangeTimestamp: Date?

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
    @ObservationIgnored private var eventBusTask: Task<Void, Never>?
    @ObservationIgnored private var quickLaunchEventTask: Task<Void, Never>?
    @ObservationIgnored private var monitoredModificationDates: [String: Date] = [:]

    var hasActiveWriteTask: Bool {
        activeTask != nil || terminalRunner.isRunning || terminalRunner.isWaitingForElevatedProcessExit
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

        wireCoordinatorCallbacks()

        if uiTestMode || isPreviewMode {
            seedIsolatedFixtures(seedDefaultQuickLaunch: true)
        }

        loadPersistedPreferences()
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
    }

    func stopListeners() {
        eventBusTask?.cancel()
        eventBusTask = nil
        quickLaunchEventTask?.cancel()
        quickLaunchEventTask = nil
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

    func cancelActiveTask() async {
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
            pendingPlanReview = PresentedActionPlan(plan: consumedPlan)
            diagnosticsLogger.withCorrelationID(correlationID, category: "deep-link")
                .info(
                    "Consumed single-use ActionPlan \(consumedPlan.planID.uuidString.lowercased()) (\(consumedPlan.operations.count) ops)."
                )
        } catch {
            lastDeepLinkError = error.localizedDescription()
            errorCenter.present(error, context: "Deep Link Plan Review", correlationID: correlationID)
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
        foregroundRefreshToken &+= 1
        diagnosticsLogger.info("Detected \(changedPaths.count) external config/inventory path change(s) on activation.")

        let brewInventoryChanged =
            changedPaths.contains(paths.homebrewCellarURL.path)
            || changedPaths.contains(paths.homebrewCaskroomURL.path)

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
        stopListeners()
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
        let report = try await environmentProbeService.cleanManagedData(
            databaseManager: databaseManager,
            options: options,
            removeShellFencedBlock: removeFenceClosure
        )

        if unregisterClaudeDesktop {
            _ = try aiClientConfigAdapter.unregisterClaudeDesktop()
        }

        // Re-initialize fresh databases and services so the running app stays cleanly functional.
        quickLauncherController.stopMonitoringHotkey()
        let container = Self.buildServiceContainer(paths: paths, logger: diagnosticsLogger, errorCenter: errorCenter)
        applyServiceContainer(container)
        wireCoordinatorCallbacks()
        loadPersistedPreferences()
        startEventListeners()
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

        return report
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
            }
        )
    }

    private func loadPersistedPreferences() {
        viewMode = (try? stateStore.uiViewMode()) ?? .recommended
        isQuickLaunchEnabled = (try? stateStore.isQuickLaunchEnabled()) ?? true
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

        let engine = quickLaunchEngine
        quickLaunchEventTask = Task {
            let innerTask = await engine.startListening(to: bus, syncShellConfig: true)
            await withTaskCancellationHandler {
                await innerTask.value
            } onCancel: {
                innerTask.cancel()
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
        case let .preferencesChanged(mode, _):
            viewMode = mode
        case .caskInventoryChanged:
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updatedIndex = await self.quickLaunchEngine.currentIndex()
                self.quickLauncherController.updateIndex(updatedIndex)
            }
        case .brewInventoryChanged, .vfoxInventoryChanged, .catalogUpdated,
            .diagnosticsUpdated, .proxyConfigChanged, .shellConfigChanged:
            break
        }
    }

    // MARK: - Foreground mtime Snapshot Helpers

    private func captureMonitoredModificationDates() -> [String: Date] {
        let monitoredURLs: [URL] = [
            paths.homebrewCellarURL,
            paths.homebrewCaskroomURL,
            paths.authoritativeBrewEnvURL,
            paths.vfoxConfigFileURL,
            paths.vfoxPluginsDirURL,
            paths.targetZshrcURL,
            paths.defaultApplicationsDirectoryURL,
            paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true),
        ]

        var result: [String: Date] = [:]
        result.reserveCapacity(monitoredURLs.count)
        for url in monitoredURLs {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                let modified = values.contentModificationDate
            {
                result[url.path] = modified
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
            InstalledInventoryRecord(kind: .formula, token: "jq", tap: "homebrew/core", installedVersion: "1.7.1"),
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.1.0",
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

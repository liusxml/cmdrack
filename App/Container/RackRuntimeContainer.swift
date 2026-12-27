import Foundation
import RackCore

/// Tier 1 non-observable dependency-injection graph holding all `RackCore` services,
/// storage repositories, use cases, and L4 headless runners.
@MainActor
struct RackRuntimeContainer {
    let paths: AppPaths
    let databaseManager: DatabaseManager
    let stateStore: StateStore
    let catalogStore: CatalogStore
    let planStore: PlanStore
    let eventBus: RackEventBus
    let fileSystemWatcher: FileSystemWatcher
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

    // Use Cases
    let onboardingBootstrapUseCase: OnboardingBootstrapUseCase
    let actionPlanWorkflowUseCase: ActionPlanWorkflowUseCase
    let workspaceSnapshotCoordinator: WorkspaceSnapshotCoordinator
    let startupJanitorUseCase: StartupJanitorUseCase

    // L4 Runners
    let terminalRunner: SwiftTermProcessRunner
    let terminalSessionManager: TerminalSessionManager
    let quickLauncherController: QuickLauncherPanelController

    static func build(
        paths: AppPaths,
        logger: DiagnosticsLogger,
        errorCenter: ErrorCenter
    ) -> RackRuntimeContainer {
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
        let fileSystemWatcher = FileSystemWatcher(paths: paths, eventBus: eventBus)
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
            eventBus: eventBus,
            catalogStore: catalogStore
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

        let onboardingBootstrapUseCase = OnboardingBootstrapUseCase(
            paths: paths,
            stateStore: stateStore,
            catalogStore: catalogStore
        )
        let actionPlanWorkflowUseCase = ActionPlanWorkflowUseCase()
        let workspaceSnapshotCoordinator = WorkspaceSnapshotCoordinator(
            catalogStore: catalogStore,
            stateStore: stateStore
        )
        let startupJanitorUseCase = StartupJanitorUseCase(
            paths: paths,
            databaseManager: dbManager
        )

        let terminalRunner = SwiftTermProcessRunner(paths: paths, logger: logger)
        let terminalSessionManager = TerminalSessionManager(
            paths: paths,
            provenanceVerifier: vfoxService.provenanceVerifier,
            commandRunner: commandRunner,
            taskRunner: terminalRunner,
            logger: logger
        )
        let quickLauncherController = QuickLauncherPanelController(
            engine: quickLaunchEngine,
            logger: logger,
            onLaunchError: { error in
                errorCenter.present(error: error, context: "Quick Launcher")
            }
        )

        return RackRuntimeContainer(
            paths: paths,
            databaseManager: dbManager,
            stateStore: stateStore,
            catalogStore: catalogStore,
            planStore: planStore,
            eventBus: eventBus,
            fileSystemWatcher: fileSystemWatcher,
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
            onboardingBootstrapUseCase: onboardingBootstrapUseCase,
            actionPlanWorkflowUseCase: actionPlanWorkflowUseCase,
            workspaceSnapshotCoordinator: workspaceSnapshotCoordinator,
            startupJanitorUseCase: startupJanitorUseCase,
            terminalRunner: terminalRunner,
            terminalSessionManager: terminalSessionManager,
            quickLauncherController: quickLauncherController
        )
    }
}

import AppKit
import Foundation
import Observation
import RackCore

enum OnboardingStage: Int, CaseIterable, Identifiable, Sendable {
    case networkProbe = 0
    case xcodeCLT = 1
    case homebrew = 2
    case vfox = 3
    case shellSetup = 4
    case summary = 5

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .networkProbe:
            String(localized: "onboarding.stage.network", defaultValue: "Network")
        case .xcodeCLT:
            String(localized: "onboarding.stage.clt", defaultValue: "Xcode CLT")
        case .homebrew:
            String(localized: "onboarding.stage.homebrew", defaultValue: "Homebrew")
        case .vfox:
            String(localized: "onboarding.stage.vfox", defaultValue: "vfox")
        case .shellSetup:
            String(localized: "onboarding.stage.shell", defaultValue: "Zsh Setup")
        case .summary:
            String(localized: "onboarding.stage.summary", defaultValue: "Summary")
        }
    }

    var systemImage: String {
        switch self {
        case .networkProbe:
            "network"
        case .xcodeCLT:
            "hammer"
        case .homebrew:
            "shippingbox"
        case .vfox:
            "wrench.and.screwdriver"
        case .shellSetup:
            "terminal"
        case .summary:
            "checkmark.seal"
        }
    }
}

internal struct GitHubLatestReleaseDTO: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: String
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case digest
        }
    }

    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }
}

/// 6-stage idempotent onboarding coordinator backed by headless `RackCore` probes and services.
@Observable
@MainActor
final class OnboardingCoordinator {
    internal static let latestHomebrewReleaseAPIURL = URL(
        string: "https://api.github.com/repos/Homebrew/brew/releases/latest"
    )!
    internal static let pollInterval: Duration = .seconds(3)

    // MARK: - Wizard State

    var currentStage: OnboardingStage = .networkProbe
    var probeReport: EnvironmentProbeReport?
    var shellScanResult: ZshStartupChainScanResult?
    var zshrcDiffPreview: TextChangePreview?
    var isProbing = false
    var isPerformingAction = false
    var isPollingCLT = false
    var isPollingHomebrew = false
    var downloadProgress: Double?
    var verifiedInstaller: VerifiedInstallerPackage?
    var stageNotice: String?
    var stageErrorMessage: String?

    // Inline Proxy Configuration (writes directly to ProxySyncService SSOT, no private proxy state)
    var isProxyEditorExpanded = false
    var proxyMode: ProxyMode = .disabled
    var manualHTTPProxy = ""
    var manualHTTPSProxy = ""
    var manualNoProxy = "localhost,127.0.0.1"
    var proxyValidationWarning: String?

    // Stage 5 (Zsh & Recommended Defaults)
    var applyRecommendedEngineDefaults = true
    var injectZshManagedFence = true
    var allowSymlinkTargetWrite = false
    var showHomebrewTerminalFallback = false
    var didApplyShellSetup = false

    // MARK: - Dependencies

    @ObservationIgnored internal let paths: AppPaths
    @ObservationIgnored internal let environmentProbeService: EnvironmentProbeService
    @ObservationIgnored internal let proxySyncService: ProxySyncService
    @ObservationIgnored internal let brewService: BrewService
    @ObservationIgnored internal let vfoxService: VfoxService
    @ObservationIgnored internal let shellConfigStore: ShellConfigStore
    @ObservationIgnored internal let stateStore: StateStore
    @ObservationIgnored internal let httpFetcher: any HTTPFetching
    @ObservationIgnored internal let commandRunner: any CommandRunning
    @ObservationIgnored internal let interactiveRunner: any InteractiveCommandRunning
    @ObservationIgnored internal let errorCenter: ErrorCenter
    @ObservationIgnored internal let logger: DiagnosticsLogger
    @ObservationIgnored internal let onComplete: @MainActor () -> Void
    @ObservationIgnored internal let onExpandTerminalDrawer: @MainActor () -> Void
    @ObservationIgnored internal let canStartMutation: @MainActor () -> Bool
    @ObservationIgnored internal let onMutationStateChanged: @MainActor (Bool) -> Void

    @ObservationIgnored internal var pollTask: Task<Void, Never>?
    @ObservationIgnored internal var downloadedInstallerArtifacts: [URL] = []
    @ObservationIgnored internal var presentationGeneration: UInt64 = 0
    @ObservationIgnored internal var isSessionActive = false

    init(
        paths: AppPaths,
        environmentProbeService: EnvironmentProbeService,
        proxySyncService: ProxySyncService,
        brewService: BrewService,
        vfoxService: VfoxService,
        shellConfigStore: ShellConfigStore,
        stateStore: StateStore,
        httpFetcher: any HTTPFetching,
        commandRunner: any CommandRunning,
        interactiveRunner: any InteractiveCommandRunning,
        errorCenter: ErrorCenter,
        logger: DiagnosticsLogger = DiagnosticsLogger(processRole: .gui, category: "onboarding"),
        onComplete: @escaping @MainActor () -> Void,
        onExpandTerminalDrawer: @escaping @MainActor () -> Void,
        canStartMutation: @escaping @MainActor () -> Bool = { true },
        onMutationStateChanged: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.paths = paths
        self.environmentProbeService = environmentProbeService
        self.proxySyncService = proxySyncService
        self.brewService = brewService
        self.vfoxService = vfoxService
        self.shellConfigStore = shellConfigStore
        self.stateStore = stateStore
        self.httpFetcher = httpFetcher
        self.commandRunner = commandRunner
        self.interactiveRunner = interactiveRunner
        self.errorCenter = errorCenter
        self.logger = logger
        self.onComplete = onComplete
        self.onExpandTerminalDrawer = onExpandTerminalDrawer
        self.canStartMutation = canStartMutation
        self.onMutationStateChanged = onMutationStateChanged
    }

    // MARK: - Computed Readiness

    var isNetworkReady: Bool {
        probeReport?.network.isOnline == true
    }

    var isCLTReady: Bool {
        probeReport?.xcodeCLT.isInstalled == true
    }

    var isHomebrewReady: Bool {
        probeReport?.homebrew.isReady == true
    }

    var isHomebrewPrefixReadOnly: Bool {
        probeReport?.homebrew.status == .prefixNotWritable
    }

    var isVfoxReady: Bool {
        probeReport?.vfox.isInstalled == true
    }

    var isShellReady: Bool {
        guard let scan = shellScanResult else { return false }
        return scan.hasManagedFence && scan.initOrderStatus == .optimal
    }

    var isTargetZshrcSymlink: Bool {
        shellScanResult?.files.first(where: { $0.role == .zshrc })?.isSymlink == true
    }

    var targetZshrcSymlinkDestination: String? {
        shellScanResult?.files.first(where: { $0.role == .zshrc })?.symlinkTarget
    }

    var canAdvanceCurrentStage: Bool {
        switch currentStage {
        case .networkProbe:
            isNetworkReady
        case .xcodeCLT:
            isCLTReady
        case .homebrew:
            isHomebrewReady
        case .vfox:
            isVfoxReady
        case .shellSetup:
            didApplyShellSetup || isShellReady
        case .summary:
            true
        }
    }

    var officialHomebrewFallbackCommand: String {
        #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)""#
    }

    var homebrewOwnershipRepairCommand: String {
        let prefix = probeReport?.homebrew.prefixPath ?? AppPaths.defaultHomebrewPrefix
        return "sudo chown -R \"$(whoami)\":admin \(ShellConfigStore.posixSingleQuoted(prefix))"
    }

    // MARK: - Lifecycle & Idempotent Probing

    func shouldPresentOnLaunch(isUITestMode: Bool) async -> Bool {
        if isUITestMode {
            return ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SHOW_ONBOARDING"] == "1"
        }

        let completed = (try? stateStore.isOnboardingCompleted()) ?? false
        if completed {
            return false
        }

        let proxy = try? proxySyncService.currentEffectiveProxyConfig()
        let report = await environmentProbeService.probeAll(proxyConfig: proxy)
        probeReport = report
        refreshShellSnapshot()
        recomputeInitialStage(from: report)

        if report.isReadyForCoreWorkflows && isShellReady {
            try? stateStore.setOnboardingCompleted(true)
            return false
        }
        return true
    }

    func prepareForPresentation() async {
        presentationGeneration &+= 1
        isSessionActive = true
        stopPolling()
        stageNotice = nil
        stageErrorMessage = nil
        await loadProxySnapshot()
        await probeAll(advanceToFirstIncomplete: true)
    }

    func handleSheetDismissed() {
        isSessionActive = false
        presentationGeneration &+= 1
        stopPolling()
        cleanupDownloadedInstallers()
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        isPollingCLT = false
        isPollingHomebrew = false
    }

    func probeAll(advanceToFirstIncomplete: Bool = false) async {
        isProbing = true
        stageErrorMessage = nil
        defer { isProbing = false }

        let proxy = try? proxySyncService.currentEffectiveProxyConfig()
        let report = await environmentProbeService.probeAll(proxyConfig: proxy)
        probeReport = report
        refreshShellSnapshot()

        if !report.network.isOnline {
            isProxyEditorExpanded = true
        }

        if report.homebrew.isReady {
            cleanupDownloadedInstallers()
        }

        if advanceToFirstIncomplete {
            recomputeInitialStage(from: report)
        }
    }

    func retryCurrentStageProbe() async {
        stageErrorMessage = nil
        stageNotice = nil
        await probeAll(advanceToFirstIncomplete: false)
    }

    func selectStage(_ stage: OnboardingStage) {
        guard currentStage != stage else { return }
        stopPolling()
        stageNotice = nil
        stageErrorMessage = nil
        currentStage = stage
        if stage == .shellSetup {
            refreshShellSnapshot()
        }
    }

    func advanceStage() {
        stopPolling()
        stageNotice = nil
        stageErrorMessage = nil
        guard let next = OnboardingStage(rawValue: currentStage.rawValue + 1) else {
            finishOnboarding()
            return
        }
        currentStage = next
        if next == .shellSetup {
            refreshShellSnapshot()
        }
    }

    func previousStage() {
        stopPolling()
        stageNotice = nil
        stageErrorMessage = nil
        guard let prev = OnboardingStage(rawValue: currentStage.rawValue - 1) else { return }
        currentStage = prev
    }

    func skipOnboarding() {
        isSessionActive = false
        presentationGeneration &+= 1
        stopPolling()
        cleanupDownloadedInstallers()
        try? stateStore.setOnboardingCompleted(true)
        logger.notice("User skipped onboarding into read-only/diagnostic mode.")
        onComplete()
    }

    func finishOnboarding() {
        isSessionActive = false
        presentationGeneration &+= 1
        stopPolling()
        cleanupDownloadedInstallers()
        try? stateStore.setOnboardingCompleted(true)
        logger.info("Onboarding completed successfully.")
        onComplete()
    }

}

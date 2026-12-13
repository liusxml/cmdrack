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

private struct GitHubLatestReleaseDTO: Decodable {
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
    private static let latestHomebrewReleaseAPIURL = URL(
        string: "https://api.github.com/repos/Homebrew/brew/releases/latest"
    )!
    private static let pollInterval: Duration = .seconds(3)

    // MARK: - Wizard State

    var currentStage: OnboardingStage = .networkProbe
    private(set) var probeReport: EnvironmentProbeReport?
    private(set) var shellScanResult: ZshStartupChainScanResult?
    private(set) var zshrcDiffPreview: TextChangePreview?
    private(set) var isProbing = false
    private(set) var isPerformingAction = false
    private(set) var isPollingCLT = false
    private(set) var isPollingHomebrew = false
    private(set) var downloadProgress: Double?
    private(set) var verifiedInstaller: VerifiedInstallerPackage?
    private(set) var stageNotice: String?
    private(set) var stageErrorMessage: String?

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
    private(set) var didApplyShellSetup = false

    // MARK: - Dependencies

    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let environmentProbeService: EnvironmentProbeService
    @ObservationIgnored private let proxySyncService: ProxySyncService
    @ObservationIgnored private let brewService: BrewService
    @ObservationIgnored private let vfoxService: VfoxService
    @ObservationIgnored private let shellConfigStore: ShellConfigStore
    @ObservationIgnored private let stateStore: StateStore
    @ObservationIgnored private let httpFetcher: any HTTPFetching
    @ObservationIgnored private let commandRunner: any CommandRunning
    @ObservationIgnored private let interactiveRunner: any InteractiveCommandRunning
    @ObservationIgnored private let errorCenter: ErrorCenter
    @ObservationIgnored private let logger: DiagnosticsLogger
    @ObservationIgnored private let onComplete: @MainActor () -> Void
    @ObservationIgnored private let onExpandTerminalDrawer: @MainActor () -> Void
    @ObservationIgnored private let canStartMutation: @MainActor () -> Bool
    @ObservationIgnored private let onMutationStateChanged: @MainActor (Bool) -> Void

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var downloadedInstallerArtifacts: [URL] = []
    @ObservationIgnored private var presentationGeneration: UInt64 = 0
    @ObservationIgnored private var isSessionActive = false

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

    // MARK: - Stage 1: Network & Proxy

    func validateInlineProxyInput() {
        guard proxyMode == .manual else {
            proxyValidationWarning = nil
            return
        }

        let candidates = [manualHTTPProxy, manualHTTPSProxy]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for candidate in candidates {
            if let scheme = BrewEnvPatcher.extractScheme(from: candidate),
                scheme != "http" && scheme != "https"
            {
                proxyValidationWarning = RackError.proxyProtocolUnsupported(
                    scheme: scheme,
                    target: "vfox"
                ).localizedDescription()
                return
            }
        }
        proxyValidationWarning = nil
    }

    func applyProxyAndReprobe() async {
        validateInlineProxyInput()
        guard proxyValidationWarning == nil else {
            stageErrorMessage = proxyValidationWarning
            return
        }

        isPerformingAction = true
        stageErrorMessage = nil
        stageNotice = nil
        defer { isPerformingAction = false }

        let config: ProxyConfig
        switch proxyMode {
        case .disabled:
            config = ProxyConfig(mode: .disabled)
        case .system:
            config = ProxyConfig(mode: .system)
        case .manual:
            let http = Self.nonEmpty(manualHTTPProxy)
            let https = Self.nonEmpty(manualHTTPSProxy) ?? http
            let noProxy = Self.nonEmpty(manualNoProxy)
            config = ProxyConfig(
                mode: .manual,
                httpProxy: http,
                httpsProxy: https,
                allProxy: nil,
                noProxy: noProxy
            )
        }

        do {
            let syncVfox = FileManager.default.isExecutableFile(atPath: paths.vfoxExecutableURL.path)
            _ = try await proxySyncService.apply(config, syncVfox: syncVfox)
            let networkResult = await environmentProbeService.probeNetwork(proxyConfig: config)
            await probeAll(advanceToFirstIncomplete: false)
            if networkResult.isOnline {
                stageNotice = String(
                    localized: "onboarding.proxy.saved_online",
                    defaultValue: "Proxy settings saved to Settings and official Homebrew endpoint is reachable."
                )
            } else {
                stageErrorMessage =
                    networkResult.errorDetail
                    ?? String(
                        localized: "onboarding.network.unreachable",
                        defaultValue: "Official Homebrew endpoint is still unreachable."
                    )
            }
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Onboarding Proxy Configuration")
        }
    }

    // MARK: - Stage 2: Xcode Command Line Tools

    func triggerXcodeCLTInstall() async {
        isPerformingAction = true
        stageErrorMessage = nil
        stageNotice = nil
        defer { isPerformingAction = false }

        let spec = CommandSpec(
            executablePath: "/usr/bin/xcode-select",
            arguments: ["--install"],
            timeout: .seconds(15),
            acceptedExitCodes: [0, 1]
        )

        do {
            _ = try await commandRunner.run(spec)
            stageNotice = String(
                localized: "onboarding.clt.polling",
                defaultValue: "Follow the macOS installer dialog. CmdRack is checking completion every 3 seconds…"
            )
            startCLTPolling()
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Xcode Command Line Tools Install")
        }
    }

    private func startCLTPolling() {
        stopPolling()
        isPollingCLT = true
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self else { return }
                let cltResult = await self.environmentProbeService.probeXcodeCLT()
                if let current = self.probeReport {
                    self.probeReport = EnvironmentProbeReport(
                        network: current.network,
                        xcodeCLT: cltResult,
                        homebrew: current.homebrew,
                        vfox: current.vfox
                    )
                }
                if cltResult.isInstalled {
                    self.isPollingCLT = false
                    self.stageNotice = String(
                        localized: "onboarding.clt.installed",
                        defaultValue: "Xcode Command Line Tools verified."
                    )
                    return
                }
            }
        }
    }

    // MARK: - Stage 3: Homebrew .pkg Verification & Native Installer.app Handoff

    func downloadVerifyAndOpenHomebrewInstaller() async {
        let generation = presentationGeneration
        isPerformingAction = true
        stageErrorMessage = nil
        stageNotice = nil
        downloadProgress = 0
        verifiedInstaller = nil
        cleanupDownloadedInstallers()
        defer { isPerformingAction = false }

        do {
            let proxy = try? proxySyncService.currentEffectiveProxyConfig()
            let (pkgURL, expectedSHA256) = try await resolveLatestHomebrewPkgAsset(proxyConfig: proxy)

            let verified = try await environmentProbeService.downloadAndVerifyHomebrewInstaller(
                from: pkgURL,
                expectedSHA256: expectedSHA256,
                proxyConfig: proxy,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.downloadProgress = progress.fractionCompleted
                    }
                }
            )

            trackDownloadedInstaller(fileURL: verified.fileURL)

            guard isSessionActive, presentationGeneration == generation else {
                cleanupDownloadedInstallers()
                return
            }

            verifiedInstaller = verified
            downloadProgress = 1.0

            let opened = NSWorkspace.shared.open(verified.fileURL)
            if opened {
                stageNotice = String(
                    localized: "onboarding.homebrew.installer_opened",
                    defaultValue:
                        "Official Homebrew package verified (Apple Developer ID Team ID \(verified.teamID)). Complete installation in macOS Installer.app…"
                )
                startHomebrewPolling()
            } else {
                stageErrorMessage = String(
                    localized: "onboarding.homebrew.open_failed",
                    defaultValue: "Verified installer package could not be opened automatically in Installer.app."
                )
            }
        } catch {
            downloadProgress = nil
            guard isSessionActive, presentationGeneration == generation else {
                cleanupDownloadedInstallers()
                return
            }
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Homebrew Installer Verification")
        }
    }

    func openTerminalAppForFallback() {
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: terminalURL, configuration: config)
    }

    func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func resolveLatestHomebrewPkgAsset(
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> (url: URL, expectedSHA256: String?) {
        let response = try await httpFetcher.fetch(
            url: Self.latestHomebrewReleaseAPIURL,
            method: "GET",
            headers: [
                "Accept": "application/vnd.github+json",
                "User-Agent": "CmdRack/\(RackCoreInfo.version)",
            ],
            etag: nil,
            timeoutTier: .apiMetadata,
            proxyConfig: proxyConfig
        )

        let release: GitHubLatestReleaseDTO
        do {
            release = try JSONDecoder().decode(GitHubLatestReleaseDTO.self, from: response.body)
        } catch {
            throw .jsonDecodeFailed(source: "GitHub Homebrew latest release", detail: error.localizedDescription)
        }

        guard
            let pkgAsset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".pkg") }),
            let downloadURL = URL(string: pkgAsset.browserDownloadURL)
        else {
            throw .pkgSignatureInvalid(detail: "Latest Homebrew release did not publish a .pkg installer asset.")
        }

        let expectedSHA256: String?
        if let rawDigest = pkgAsset.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
            rawDigest.lowercased().hasPrefix("sha256:")
        {
            expectedSHA256 = String(rawDigest.dropFirst("sha256:".count))
        } else {
            expectedSHA256 = nil
        }

        return (downloadURL, expectedSHA256)
    }

    private func startHomebrewPolling() {
        stopPolling()
        isPollingHomebrew = true
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self else { return }
                let brewResult = await self.environmentProbeService.probeHomebrew()
                if let current = self.probeReport {
                    self.probeReport = EnvironmentProbeReport(
                        network: current.network,
                        xcodeCLT: current.xcodeCLT,
                        homebrew: brewResult,
                        vfox: current.vfox
                    )
                }
                if brewResult.isReady {
                    self.isPollingHomebrew = false
                    self.cleanupDownloadedInstallers()
                    self.stageNotice = String(
                        localized: "onboarding.homebrew.ready",
                        defaultValue: "Homebrew is installed and writable."
                    )
                    return
                }
                if brewResult.status == .prefixNotWritable {
                    self.isPollingHomebrew = false
                    self.cleanupDownloadedInstallers()
                    return
                }
            }
        }
    }

    private func trackDownloadedInstaller(fileURL: URL) {
        let parentDir = fileURL.deletingLastPathComponent()
        let downloadsRoot = paths.downloadsDirURL.standardizedFileURL.path
        let artifactURL =
            parentDir.deletingLastPathComponent().standardizedFileURL.path == downloadsRoot
            ? parentDir
            : fileURL
        if !downloadedInstallerArtifacts.contains(artifactURL) {
            downloadedInstallerArtifacts.append(artifactURL)
        }
    }

    private func cleanupDownloadedInstallers() {
        let artifacts = downloadedInstallerArtifacts
        downloadedInstallerArtifacts.removeAll()
        for url in artifacts {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Stage 4: vfox Installation via Interactive PTY

    func installVfoxViaHomebrew() async {
        guard canStartMutation() else {
            let busyError = RackError.engineBusy(engine: "cmdrack", activeTask: "Managed data maintenance")
            stageErrorMessage = busyError.localizedDescription()
            errorCenter.present(busyError, context: "Onboarding vfox Install")
            return
        }

        isPerformingAction = true
        onMutationStateChanged(true)
        stageErrorMessage = nil
        stageNotice = nil
        defer {
            isPerformingAction = false
            onMutationStateChanged(false)
        }

        onExpandTerminalDrawer()
        do {
            let plan = try await brewService.plan(
                action: .install,
                kind: .formula,
                target: "vfox",
                bypassRuntimeGuardrail: true
            )
            let result = try await brewService.execute(
                plan: plan,
                interactiveRunner: interactiveRunner
            )
            if result.wasCancelled {
                stageNotice = String(
                    localized: "onboarding.vfox.cancelled",
                    defaultValue: "vfox installation was cancelled."
                )
                return
            }

            let vfoxResult = await environmentProbeService.probeVfox()
            if let current = probeReport {
                probeReport = EnvironmentProbeReport(
                    network: current.network,
                    xcodeCLT: current.xcodeCLT,
                    homebrew: current.homebrew,
                    vfox: vfoxResult
                )
            }
            if vfoxResult.isInstalled {
                stageNotice = String(
                    localized: "onboarding.vfox.installed",
                    defaultValue: "vfox installed and verified."
                )
            }
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Onboarding vfox Install")
        }
    }

    // MARK: - Stage 5: Recommended Defaults & Zsh Managed Fence

    func applyShellAndRecommendedDefaults() async {
        guard canStartMutation() else {
            let busyError = RackError.engineBusy(engine: "cmdrack", activeTask: "Managed data maintenance")
            stageErrorMessage = busyError.localizedDescription()
            errorCenter.present(busyError, context: "Onboarding Zsh Setup")
            return
        }

        isPerformingAction = true
        onMutationStateChanged(true)
        stageErrorMessage = nil
        stageNotice = nil
        defer {
            isPerformingAction = false
            onMutationStateChanged(false)
        }

        do {
            if applyRecommendedEngineDefaults {
                if isHomebrewReady {
                    _ = try brewService.applyBrewEnvSettings(.recommendedDefaults)
                }
                if isVfoxReady {
                    try await vfoxService.setConfig(key: "path.mode", value: "baseline")
                    try await vfoxService.setConfig(key: "legacyVersionFile.enable", value: "true")
                    try await vfoxService.setConfig(key: "legacyVersionFile.strategy", value: "specified")
                }
            }

            if injectZshManagedFence {
                _ = try await shellConfigStore.syncManagedShellFromStateStore(
                    includeBrewShellenv: true,
                    includeVfoxActivate: true
                )
                _ = try await shellConfigStore.injectManagedFenceIntoZshrc(
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite
                )
            }

            refreshShellSnapshot()
            if injectZshManagedFence, shellScanResult?.initOrderStatus == .outOfOrder {
                didApplyShellSetup = false
                let summary = shellScanResult?.diagnosticSummary ?? ""
                stageErrorMessage = String(
                    localized: "onboarding.shell.out_of_order_guidance",
                    defaultValue:
                        "Managed block added, but an earlier vfox activation outside CmdRack's block still runs before Homebrew shellenv (\(summary)). Move or remove that earlier vfox line and click Re-check, or uncheck Zsh fence injection to opt out."
                )
            } else {
                didApplyShellSetup = true
                stageNotice =
                    injectZshManagedFence
                    ? String(
                        localized: "onboarding.shell.applied",
                        defaultValue: "Shell initialization and recommended defaults applied safely."
                    )
                    : String(
                        localized: "onboarding.shell.applied_without_fence",
                        defaultValue: "Recommended settings applied (Zsh managed block skipped by choice)."
                    )
            }
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Onboarding Zsh Setup")
        }
    }

    // MARK: - Private Helpers

    private func loadProxySnapshot() async {
        guard let snapshot = try? await proxySyncService.readNativeSnapshot() else {
            return
        }
        proxyMode = snapshot.mode
        manualHTTPProxy = snapshot.brewEnvConfig.httpProxy ?? snapshot.effectiveConfig.httpProxy ?? ""
        manualHTTPSProxy = snapshot.brewEnvConfig.httpsProxy ?? snapshot.effectiveConfig.httpsProxy ?? ""
        if let noProxy = snapshot.brewEnvConfig.noProxy, !noProxy.isEmpty {
            manualNoProxy = noProxy
        }
        validateInlineProxyInput()
    }

    private func refreshShellSnapshot() {
        shellScanResult = try? shellConfigStore.scanStartupChain()
        zshrcDiffPreview = try? shellConfigStore.previewManagedFenceInjection()
    }

    private func recomputeInitialStage(from report: EnvironmentProbeReport) {
        if !report.network.isOnline {
            currentStage = .networkProbe
        } else if !report.xcodeCLT.isInstalled {
            currentStage = .xcodeCLT
        } else if !report.homebrew.isReady {
            currentStage = .homebrew
        } else if !report.vfox.isInstalled {
            currentStage = .vfox
        } else if !isShellReady {
            currentStage = .shellSetup
        } else {
            currentStage = .summary
        }
    }

    private static func nonEmpty(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

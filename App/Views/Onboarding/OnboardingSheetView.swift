import RackCore
import SwiftUI

struct OnboardingSheetView: View {
    @Environment(AppShellState.self) private var appState

    var body: some View {
        let coordinator = appState.onboardingCoordinator
        OnboardingSheetContent(
            coordinator: coordinator,
            isCleaningManagedData: appState.isCleaningManagedData
        )
    }
}

private struct OnboardingSheetContent: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    @Bindable var coordinator: OnboardingCoordinator
    let isCleaningManagedData: Bool

    private var primarySheetAction: RackSheetPrimaryAction {
        if coordinator.currentStage == .summary {
            return RackSheetPrimaryAction(
                String(localized: "onboarding.action.done", defaultValue: "Finish"),
                accessibilityID: "cmdrack.onboarding.done"
            ) {
                coordinator.finishOnboarding()
            }
        }
        return RackSheetPrimaryAction(
            String(localized: "onboarding.action.next", defaultValue: "Continue"),
            accessibilityID: "cmdrack.onboarding.next",
            isDisabled: !coordinator.canAdvanceCurrentStage
        ) {
            coordinator.advanceStage()
        }
    }

    var body: some View {
        RackSheetScaffold(
            title: String(localized: "onboarding.header.title", defaultValue: "CmdRack Environment Setup"),
            subtitle: String(
                localized: "onboarding.header.subtitle",
                defaultValue: "Idempotent verification for Xcode CLT, Homebrew, vfox, and Zsh startup order."
            ),
            systemImage: "shippingbox.fill",
            tone: .accent,
            scrollsBody: true,
            sizing: RackSheetSizing(minWidth: 640, idealWidth: 700, minHeight: 480, idealHeight: 560),
            cancel: RackSheetCancelAction(
                String(localized: "onboarding.action.skip", defaultValue: "Skip Setup"),
                accessibilityID: "cmdrack.onboarding.skip"
            ) {
                coordinator.skipOnboarding()
            },
            primary: primarySheetAction
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                stageBody

                if let notice = coordinator.stageNotice {
                    RackInlineBanner(
                        severity: .success,
                        style: .insetCard,
                        message: notice,
                        expandsMessage: true
                    )
                }

                if let errorMessage = coordinator.stageErrorMessage {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        message: errorMessage,
                        expandsMessage: true
                    )
                }
            }
        }
        .headerTrailing {
            if coordinator.isProbing {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .subHeader {
            stageStepper
        }
        .secondaryFooter {
            if coordinator.currentStage != .networkProbe {
                Button(String(localized: "common.back", defaultValue: "Back")) {
                    coordinator.previousStage()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            Button {
                Task { await coordinator.retryCurrentStageProbe() }
            } label: {
                Label(
                    String(localized: "onboarding.action.retry", defaultValue: "Re-check"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(coordinator.isProbing)
            .accessibilityIdentifier("cmdrack.onboarding.retry")
        }
        .task {
            await coordinator.prepareForPresentation()
        }
        .onDisappear {
            coordinator.handleSheetDismissed()
        }
    }

    // MARK: - Tri-Lingual Adaptive 6-Stage Stepper

    private var stageStepper: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: RackSpacing.xs) {
                ForEach(OnboardingStage.allCases) { stage in
                    let isCurrent = stage == coordinator.currentStage
                    Button {
                        coordinator.selectStage(stage)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: iconForStage(stage))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(colorForStage(stage))
                                .accessibilityHidden(true)
                            Text(stage.title)
                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .padding(.horizontal, RackSpacing.sm)
                        .padding(.vertical, 6)
                        .background(
                            isCurrent
                                ? RackSemanticTone.accent.backgroundTint(contrast: colorSchemeContrast)
                                : Color.clear,
                            in: Capsule()
                        )
                        .overlay {
                            if isCurrent {
                                Capsule().strokeBorder(
                                    RackSemanticTone.accent.borderColor(
                                        contrast: colorSchemeContrast,
                                        differentiateWithoutColor: differentiateWithoutColor
                                    ),
                                    lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                                )
                            }
                        }
                        .rackTouchHitTarget()
                    }
                    .buttonStyle(RackPlainPressButtonStyle())
                }
            }
            .padding(.horizontal, RackSpacing.lg)
            .padding(.vertical, RackSpacing.xxs)
        }
    }

    // MARK: - Stage Content

    @ViewBuilder
    private var stageBody: some View {
        switch coordinator.currentStage {
        case .networkProbe:
            networkStageView
        case .xcodeCLT:
            xcodeCLTStageView
        case .homebrew:
            homebrewStageView
        case .vfox:
            vfoxStageView
        case .shellSetup:
            shellSetupStageView
        case .summary:
            summaryStageView
        }
    }

    private var networkStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(localized: "onboarding.network.title", defaultValue: "Network Connectivity & Proxy"),
                subtitle: String(
                    localized: "onboarding.network.subtitle",
                    defaultValue:
                        "Checks reachability to official Homebrew endpoints. Configure a unified proxy if direct access is blocked."
                )
            )

            if let net = coordinator.probeReport?.network {
                HStack(spacing: RackSpacing.sm) {
                    Image(systemName: net.isOnline ? "checkmark.circle.fill" : "wifi.exclamationmark")
                        .foregroundStyle(net.isOnline ? RackSemanticColor.success : RackSemanticColor.warning)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            net.isOnline
                                ? String(
                                    localized: "onboarding.network.online",
                                    defaultValue: "Official Homebrew API Reachable")
                                : String(
                                    localized: "onboarding.network.offline",
                                    defaultValue: "Direct Connection Unreachable")
                        )
                        .font(RackTypography.rowTitle)
                        Text(verbatim: "\(net.probeURL.absoluteString) · \(net.latencyMS) ms")
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Spacer(minLength: RackSpacing.xs)
                }
                .rackSectionCardSurface(padding: RackSpacing.sm)
            }

            DisclosureGroup(
                isExpanded: $coordinator.isProxyEditorExpanded,
                content: {
                    VStack(alignment: .leading, spacing: RackSpacing.sm) {
                        Picker(
                            String(localized: "settings.proxy.mode", defaultValue: "Proxy Mode"),
                            selection: $coordinator.proxyMode
                        ) {
                            Text(String(localized: "settings.proxy.mode.disabled", defaultValue: "Disabled"))
                                .tag(ProxyMode.disabled)
                            Text(String(localized: "settings.proxy.mode.system", defaultValue: "System Proxy"))
                                .tag(ProxyMode.system)
                            Text(String(localized: "settings.proxy.mode.manual", defaultValue: "Manual"))
                                .tag(ProxyMode.manual)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: coordinator.proxyMode) { _, _ in
                            coordinator.validateInlineProxyInput()
                        }

                        if coordinator.proxyMode == .system {
                            Text(
                                String(
                                    localized: "onboarding.proxy.system_note",
                                    defaultValue:
                                        "System proxy is injected dynamically into CmdRack subprocesses without writing static files."
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        } else if coordinator.proxyMode == .manual {
                            TextField(
                                String(
                                    localized: "settings.proxy.http_placeholder", defaultValue: "http://127.0.0.1:7890"),
                                text: $coordinator.manualHTTPProxy
                            )
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: coordinator.manualHTTPProxy) { _, _ in
                                coordinator.validateInlineProxyInput()
                            }

                            TextField(
                                String(
                                    localized: "settings.proxy.https_placeholder",
                                    defaultValue: "HTTPS Proxy (optional, defaults to HTTP)"),
                                text: $coordinator.manualHTTPSProxy
                            )
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: coordinator.manualHTTPSProxy) { _, _ in
                                coordinator.validateInlineProxyInput()
                            }

                            TextField(
                                String(
                                    localized: "settings.proxy.no_proxy_placeholder",
                                    defaultValue: "No Proxy (comma-separated)"),
                                text: $coordinator.manualNoProxy
                            )
                            .textFieldStyle(.roundedBorder)

                            if let warning = coordinator.proxyValidationWarning {
                                RackInlineBanner(
                                    severity: .error,
                                    style: .insetCard,
                                    message: warning
                                )
                            }
                        }

                        Button {
                            Task { await coordinator.applyProxyAndReprobe() }
                        } label: {
                            Label(
                                String(
                                    localized: "onboarding.proxy.save_retest",
                                    defaultValue: "Save to Settings & Re-test"),
                                systemImage: "network.badge.shield.half.filled"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(
                            coordinator.isPerformingAction
                                || (coordinator.proxyMode == .manual && coordinator.proxyValidationWarning != nil)
                        )
                    }
                    .padding(.top, RackSpacing.xs)
                },
                label: {
                    Text(
                        String(
                            localized: "onboarding.proxy.configure_toggle",
                            defaultValue: "Configure Unified Proxy (Saved Directly to Settings)"
                        )
                    )
                    .font(.subheadline.weight(.medium))
                }
            )
            .rackSectionCardSurface(padding: RackSpacing.sm)
        }
    }

    private var xcodeCLTStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(localized: "onboarding.clt.title", defaultValue: "Xcode Command Line Tools"),
                subtitle: String(
                    localized: "onboarding.clt.subtitle",
                    defaultValue:
                        "Verifies xcode-select -p, clang, and git non-interactively before installing Homebrew."
                )
            )

            if let clt = coordinator.probeReport?.xcodeCLT {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    probeCheckRow(
                        label: "xcode-select -p",
                        value: clt.developerDirectory
                            ?? String(localized: "common.not_detected", defaultValue: "Not detected"),
                        ok: clt.developerDirectory != nil
                    )
                    probeCheckRow(
                        label: "clang",
                        value: clt.clangVersion
                            ?? String(localized: "common.not_detected", defaultValue: "Not detected"),
                        ok: clt.clangVersion != nil
                    )
                    probeCheckRow(
                        label: "git",
                        value: clt.gitVersion ?? String(localized: "common.not_detected", defaultValue: "Not detected"),
                        ok: clt.gitVersion != nil
                    )
                }
                .rackSectionCardSurface(padding: RackSpacing.sm)
            }

            if !coordinator.isCLTReady {
                HStack(spacing: RackSpacing.sm) {
                    Button {
                        Task { await coordinator.triggerXcodeCLTInstall() }
                    } label: {
                        Label(
                            String(
                                localized: "onboarding.clt.install_button",
                                defaultValue: "Install Xcode Command Line Tools"),
                            systemImage: "arrow.down.circle"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(coordinator.isPerformingAction)

                    if coordinator.isPollingCLT {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(localized: "onboarding.polling_active", defaultValue: "Checking every 3s…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var homebrewStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(localized: "onboarding.homebrew.title", defaultValue: "Homebrew (Apple Silicon)"),
                subtitle: String(
                    localized: "onboarding.homebrew.subtitle",
                    defaultValue:
                        "Downloads and verifies the official signed & notarized Homebrew .pkg, then hands off to native macOS Installer.app."
                )
            )

            if let brew = coordinator.probeReport?.homebrew {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    probeCheckRow(
                        label: "Homebrew",
                        value: brew.version ?? String(localized: "common.not_installed", defaultValue: "Not installed"),
                        ok: brew.isInstalled
                    )
                    probeCheckRow(
                        label: brew.prefixPath,
                        value: brew.isPrefixWritable
                            ? String(
                                localized: "onboarding.homebrew.writable", defaultValue: "Writable by current user")
                            : String(
                                localized: "onboarding.homebrew.not_writable",
                                defaultValue: "Not writable by current user"),
                        ok: brew.isPrefixWritable
                    )
                }
                .rackSectionCardSurface(padding: RackSpacing.sm)
            }

            if coordinator.isHomebrewPrefixReadOnly {
                VStack(alignment: .leading, spacing: RackSpacing.sm) {
                    Text(
                        String(
                            localized: "onboarding.homebrew.non_admin_guidance",
                            defaultValue:
                                "Your account cannot write to the Homebrew prefix. Ask an administrator to repair ownership with the command below, or skip setup to use CmdRack in read-only diagnostic mode."
                        )
                    )
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(alignment: .center, spacing: RackSpacing.xs) {
                        RackCodeContainer(
                            text: coordinator.homebrewOwnershipRepairCommand,
                            axes: .horizontal
                        )

                        Button {
                            coordinator.copyToPasteboard(coordinator.homebrewOwnershipRepairCommand)
                        } label: {
                            Label(String(localized: "common.copy", defaultValue: "Copy"), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
                .padding(RackSpacing.sm)
                .background(
                    RackSemanticTone.warning.backgroundTint(contrast: colorSchemeContrast),
                    in: RackRadius.controlShape
                )
                .overlay {
                    RackRadius.controlShape.strokeBorder(
                        RackSemanticTone.warning.borderColor(
                            contrast: colorSchemeContrast,
                            differentiateWithoutColor: differentiateWithoutColor
                        ),
                        lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                    )
                }
            } else if !coordinator.isHomebrewReady {
                VStack(alignment: .leading, spacing: RackSpacing.sm) {
                    HStack(spacing: RackSpacing.sm) {
                        Button {
                            Task { await coordinator.downloadVerifyAndOpenHomebrewInstaller() }
                        } label: {
                            Label(
                                String(
                                    localized: "onboarding.homebrew.download_install",
                                    defaultValue: "Download & Verify Official Homebrew .pkg"
                                ),
                                systemImage: "checkmark.shield"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(coordinator.isPerformingAction)

                        if coordinator.isPollingHomebrew {
                            ProgressView()
                                .controlSize(.small)
                            Text(String(localized: "onboarding.polling_active", defaultValue: "Checking every 3s…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let progress = coordinator.downloadProgress {
                        ProgressView(value: progress) {
                            Text(
                                String(
                                    localized: "onboarding.homebrew.downloading",
                                    defaultValue: "Downloading and verifying Homebrew installer…"
                                )
                            )
                            .font(.caption)
                        }
                    }

                    DisclosureGroup(
                        isExpanded: $coordinator.showHomebrewTerminalFallback,
                        content: {
                            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                                RackCodeContainer(
                                    text: coordinator.officialHomebrewFallbackCommand,
                                    axes: .horizontal
                                )

                                HStack(spacing: RackSpacing.xs) {
                                    Button {
                                        coordinator.copyToPasteboard(coordinator.officialHomebrewFallbackCommand)
                                    } label: {
                                        Label(
                                            String(localized: "common.copy_command", defaultValue: "Copy Command"),
                                            systemImage: "doc.on.doc"
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.regular)

                                    Button {
                                        coordinator.openTerminalAppForFallback()
                                    } label: {
                                        Label(
                                            String(
                                                localized: "onboarding.homebrew.open_terminal",
                                                defaultValue: "Open Terminal.app"),
                                            systemImage: "terminal"
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.regular)
                                }
                            }
                            .padding(.top, RackSpacing.xs)
                        },
                        label: {
                            Text(
                                String(
                                    localized: "onboarding.homebrew.terminal_fallback",
                                    defaultValue: "Terminal Fallback (Official Install Script)"
                                )
                            )
                            .font(.subheadline.weight(.medium))
                        }
                    )
                    .rackSectionCardSurface(padding: RackSpacing.sm)
                }
            }
        }
    }

    private var vfoxStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(localized: "onboarding.vfox.title", defaultValue: "Install vfox Runtime Manager"),
                subtitle: String(
                    localized: "onboarding.vfox.subtitle",
                    defaultValue:
                        "vfox manages language SDKs (Node.js, Python, Java, Go, Rust, Bun, etc.) cleanly without Homebrew PATH shadowing."
                )
            )

            if let vfox = coordinator.probeReport?.vfox {
                probeCheckRow(
                    label: "vfox",
                    value: vfox.version ?? String(localized: "common.not_installed", defaultValue: "Not installed"),
                    ok: vfox.isInstalled
                )
                .rackSectionCardSurface(padding: RackSpacing.sm)
            }

            if !coordinator.isVfoxReady {
                Button {
                    Task { await coordinator.installVfoxViaHomebrew() }
                } label: {
                    Label(
                        String(localized: "onboarding.vfox.install_button", defaultValue: "Install vfox via Homebrew"),
                        systemImage: "arrow.down.circle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(
                    coordinator.isPerformingAction || !coordinator.isHomebrewReady || isCleaningManagedData)
            }
        }
    }

    private var shellSetupStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(
                    localized: "onboarding.shell.title", defaultValue: "Zsh Startup Chain & Recommended Defaults"),
                subtitle: String(
                    localized: "onboarding.shell.subtitle",
                    defaultValue:
                        "Inserts a reversible 4-line fenced block into your target .zshrc sourcing $HOME/.config/cmdrack/shell.zsh, ensuring Homebrew loads before vfox."
                )
            )

            if let scan = coordinator.shellScanResult {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    probeCheckRow(
                        label: String(localized: "onboarding.shell.order_label", defaultValue: "Zsh Init Order"),
                        value: scan.diagnosticSummary,
                        ok: scan.initOrderStatus == .optimal
                    )
                    probeCheckRow(
                        label: String(localized: "onboarding.shell.fence_label", defaultValue: "CmdRack Fenced Block"),
                        value: scan.hasManagedFence
                            ? String(localized: "common.configured", defaultValue: "Configured")
                            : String(localized: "common.not_configured", defaultValue: "Not configured"),
                        ok: scan.hasManagedFence
                    )
                }
                .rackSectionCardSurface(padding: RackSpacing.sm)
            }

            Toggle(
                String(
                    localized: "onboarding.shell.recommended_toggle",
                    defaultValue:
                        "Apply recommended Homebrew & vfox defaults (HOMEBREW_NO_ENV_HINTS, path.mode=baseline)"
                ),
                isOn: $coordinator.applyRecommendedEngineDefaults
            )

            Toggle(
                String(
                    localized: "onboarding.shell.fence_toggle",
                    defaultValue: "Install 4-line managed fence in target .zshrc (with backup & /bin/zsh -n check)"
                ),
                isOn: $coordinator.injectZshManagedFence
            )

            if coordinator.isTargetZshrcSymlink {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    Text(
                        String(
                            localized: "onboarding.shell.symlink_warning",
                            defaultValue:
                                "Your target .zshrc is a symbolic link pointing to \(coordinator.targetZshrcSymlinkDestination ?? "another file"). Confirm below to update the symlink target safely."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(RackSemanticTone.warning.foregroundColor)
                    .fixedSize(horizontal: false, vertical: true)

                    Toggle(
                        String(
                            localized: "onboarding.shell.allow_symlink_toggle",
                            defaultValue: "Allow updating the resolved dotfiles symlink target"
                        ),
                        isOn: $coordinator.allowSymlinkTargetWrite
                    )
                }
                .padding(RackSpacing.sm)
                .background(
                    RackSemanticTone.warning.backgroundTint(contrast: colorSchemeContrast),
                    in: RackRadius.controlShape
                )
                .overlay {
                    RackRadius.controlShape.strokeBorder(
                        RackSemanticTone.warning.borderColor(
                            contrast: colorSchemeContrast,
                            differentiateWithoutColor: differentiateWithoutColor
                        ),
                        lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                    )
                }
            }

            if let preview = coordinator.zshrcDiffPreview, preview.hasChanges {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    Text(
                        String(
                            localized: "onboarding.shell.diff_heading", defaultValue: "Proposed .zshrc Change Preview")
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                    RackCodeContainer(axes: .horizontal) {
                        RackUnifiedDiffView(diffText: preview.unifiedDiff)
                    }
                }
            }

            Button {
                Task { await coordinator.applyShellAndRecommendedDefaults() }
            } label: {
                Label(
                    String(localized: "onboarding.shell.apply_button", defaultValue: "Apply Configuration"),
                    systemImage: "checkmark.circle"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(coordinator.isPerformingAction || isCleaningManagedData)
        }
    }

    private var summaryStageView: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            stageHeading(
                title: String(localized: "onboarding.summary.title", defaultValue: "Ready to Use CmdRack"),
                subtitle: String(
                    localized: "onboarding.summary.subtitle",
                    defaultValue:
                        "Review your verified environment status. You can re-run this wizard anytime from Settings."
                )
            )

            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                probeCheckRow(
                    label: String(localized: "onboarding.stage.network", defaultValue: "Network"),
                    value: coordinator.isNetworkReady
                        ? String(localized: "common.ready", defaultValue: "Ready")
                        : String(localized: "common.offline", defaultValue: "Offline"),
                    ok: coordinator.isNetworkReady
                )
                probeCheckRow(
                    label: String(localized: "onboarding.stage.clt", defaultValue: "Xcode CLT"),
                    value: coordinator.probeReport?.xcodeCLT.developerDirectory
                        ?? String(localized: "common.not_installed", defaultValue: "Not installed"),
                    ok: coordinator.isCLTReady
                )
                probeCheckRow(
                    label: "Homebrew",
                    value: coordinator.probeReport?.homebrew.version
                        ?? String(localized: "common.not_installed", defaultValue: "Not installed"),
                    ok: coordinator.isHomebrewReady
                )
                probeCheckRow(
                    label: "vfox",
                    value: coordinator.probeReport?.vfox.version
                        ?? String(localized: "common.not_installed", defaultValue: "Not installed"),
                    ok: coordinator.isVfoxReady
                )
                probeCheckRow(
                    label: String(localized: "onboarding.stage.shell", defaultValue: "Zsh Setup"),
                    value: coordinator.shellScanResult?.diagnosticSummary
                        ?? String(localized: "common.not_configured", defaultValue: "Not configured"),
                    ok: coordinator.isShellReady
                )
            }
            .rackSectionCardSurface(padding: RackSpacing.md)
        }
    }

    // MARK: - Shared Helpers

    private func stageHeading(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func probeCheckRow(label: String, value: String, ok: Bool) -> some View {
        HStack(alignment: .top, spacing: RackSpacing.sm) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? RackSemanticColor.success : .secondary)
                .accessibilityHidden(true)
            Text(label)
                .font(.callout.weight(.medium))
                .frame(width: 140, alignment: .leading)
            Text(value)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private func iconForStage(_ stage: OnboardingStage) -> String {
        switch stage {
        case .networkProbe:
            coordinator.isNetworkReady ? "checkmark.circle.fill" : stage.systemImage
        case .xcodeCLT:
            coordinator.isCLTReady ? "checkmark.circle.fill" : stage.systemImage
        case .homebrew:
            coordinator.isHomebrewReady ? "checkmark.circle.fill" : stage.systemImage
        case .vfox:
            coordinator.isVfoxReady ? "checkmark.circle.fill" : stage.systemImage
        case .shellSetup:
            coordinator.isShellReady ? "checkmark.circle.fill" : stage.systemImage
        case .summary:
            stage.systemImage
        }
    }

    private func colorForStage(_ stage: OnboardingStage) -> Color {
        switch stage {
        case .networkProbe where coordinator.isNetworkReady,
            .xcodeCLT where coordinator.isCLTReady,
            .homebrew where coordinator.isHomebrewReady,
            .vfox where coordinator.isVfoxReady,
            .shellSetup where coordinator.isShellReady:
            RackSemanticColor.success
        default:
            stage == coordinator.currentStage ? Color.accentColor : .secondary
        }
    }
}

#Preview("Onboarding Setup") {
    OnboardingSheetView()
        .environment(AppShellState.preview())
}

import RackCore
import SwiftUI

struct OnboardingSheetView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let coordinator = appState.onboardingCoordinator
        OnboardingSheetContent(
            coordinator: coordinator,
            isCleaningManagedData: appState.isCleaningManagedData
        )
    }
}

private struct OnboardingSheetContent: View {
    @Bindable var coordinator: OnboardingCoordinator
    let isCleaningManagedData: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            stageStepper
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stageBody

                    if let notice = coordinator.stageNotice {
                        statusBanner(message: notice, systemImage: "checkmark.circle.fill", tint: .green)
                    }

                    if let errorMessage = coordinator.stageErrorMessage {
                        statusBanner(message: errorMessage, systemImage: "exclamationmark.triangle.fill", tint: .orange)
                    }
                }
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footerBar
        }
        .frame(width: 700, height: 560)
        .task {
            await coordinator.prepareForPresentation()
        }
        .onDisappear {
            coordinator.handleSheetDismissed()
        }
    }

    // MARK: - Header & 6-Stage Stepper

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "onboarding.header.title", defaultValue: "CmdRack Environment Setup"))
                    .font(.headline)
                Text(
                    String(
                        localized: "onboarding.header.subtitle",
                        defaultValue: "Idempotent verification for Xcode CLT, Homebrew, vfox, and Zsh startup order."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if coordinator.isProbing {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var stageStepper: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingStage.allCases) { stage in
                Button {
                    coordinator.selectStage(stage)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: iconForStage(stage))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(colorForStage(stage))
                        Text(stage.title)
                            .font(.caption.weight(stage == coordinator.currentStage ? .semibold : .regular))
                            .foregroundStyle(stage == coordinator.currentStage ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(
                        stage == coordinator.currentStage
                            ? Color.accentColor.opacity(0.14)
                            : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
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
        VStack(alignment: .leading, spacing: 14) {
            stageHeading(
                title: String(localized: "onboarding.network.title", defaultValue: "Network Connectivity & Proxy"),
                subtitle: String(
                    localized: "onboarding.network.subtitle",
                    defaultValue:
                        "Checks reachability to official Homebrew endpoints. Configure a unified proxy if direct access is blocked."
                )
            )

            if let net = coordinator.probeReport?.network {
                HStack(spacing: 10) {
                    Image(systemName: net.isOnline ? "checkmark.circle.fill" : "wifi.exclamationmark")
                        .foregroundStyle(net.isOnline ? .green : .orange)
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
                        .font(.body.weight(.medium))
                        Text("\(net.probeURL.absoluteString) · \(net.latencyMS) ms")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            DisclosureGroup(
                isExpanded: $coordinator.isProxyEditorExpanded,
                content: {
                    VStack(alignment: .leading, spacing: 12) {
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
                                Text(warning)
                                    .font(.caption)
                                    .foregroundStyle(.red)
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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            coordinator.isPerformingAction
                                || (coordinator.proxyMode == .manual && coordinator.proxyValidationWarning != nil)
                        )
                    }
                    .padding(.top, 8)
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
            .padding(12)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var xcodeCLTStageView: some View {
        VStack(alignment: .leading, spacing: 14) {
            stageHeading(
                title: String(localized: "onboarding.clt.title", defaultValue: "Xcode Command Line Tools"),
                subtitle: String(
                    localized: "onboarding.clt.subtitle",
                    defaultValue:
                        "Verifies xcode-select -p, clang, and git non-interactively before installing Homebrew."
                )
            )

            if let clt = coordinator.probeReport?.xcodeCLT {
                VStack(alignment: .leading, spacing: 8) {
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
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !coordinator.isCLTReady {
                HStack(spacing: 12) {
                    Button {
                        Task { await coordinator.triggerXcodeCLTInstall() }
                    } label: {
                        Label(
                            String(
                                localized: "onboarding.clt.install_button",
                                defaultValue: "Install Xcode Command Line Tools"),
                            systemImage: "arrow.down.circle"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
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
        VStack(alignment: .leading, spacing: 14) {
            stageHeading(
                title: String(localized: "onboarding.homebrew.title", defaultValue: "Homebrew (Apple Silicon)"),
                subtitle: String(
                    localized: "onboarding.homebrew.subtitle",
                    defaultValue:
                        "Downloads and verifies the official signed & notarized Homebrew .pkg, then hands off to native macOS Installer.app."
                )
            )

            if let brew = coordinator.probeReport?.homebrew {
                VStack(alignment: .leading, spacing: 8) {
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
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if coordinator.isHomebrewPrefixReadOnly {
                VStack(alignment: .leading, spacing: 10) {
                    Text(
                        String(
                            localized: "onboarding.homebrew.non_admin_guidance",
                            defaultValue:
                                "Your account cannot write to the Homebrew prefix. Ask an administrator to repair ownership with the command below, or skip setup to use CmdRack in read-only diagnostic mode."
                        )
                    )
                    .font(.callout)

                    HStack(spacing: 8) {
                        Text(coordinator.homebrewOwnershipRepairCommand)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )

                        Button {
                            coordinator.copyToPasteboard(coordinator.homebrewOwnershipRepairCommand)
                        } label: {
                            Label(String(localized: "common.copy", defaultValue: "Copy"), systemImage: "doc.on.doc")
                                .frame(minHeight: 36)
                                .padding(.horizontal, 6)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .padding(12)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !coordinator.isHomebrewReady {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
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
                            VStack(alignment: .leading, spacing: 8) {
                                Text(coordinator.officialHomebrewFallbackCommand)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        Color(nsColor: .textBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )

                                HStack(spacing: 10) {
                                    Button {
                                        coordinator.copyToPasteboard(coordinator.officialHomebrewFallbackCommand)
                                    } label: {
                                        Label(
                                            String(localized: "common.copy_command", defaultValue: "Copy Command"),
                                            systemImage: "doc.on.doc"
                                        )
                                        .frame(minHeight: 36)
                                        .padding(.horizontal, 6)
                                        .contentShape(Rectangle())
                                    }

                                    Button {
                                        coordinator.openTerminalAppForFallback()
                                    } label: {
                                        Label(
                                            String(
                                                localized: "onboarding.homebrew.open_terminal",
                                                defaultValue: "Open Terminal.app"),
                                            systemImage: "terminal"
                                        )
                                        .frame(minHeight: 36)
                                        .padding(.horizontal, 6)
                                        .contentShape(Rectangle())
                                    }
                                }
                            }
                            .padding(.top, 6)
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
                }
            }
        }
    }

    private var vfoxStageView: some View {
        VStack(alignment: .leading, spacing: 14) {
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
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !coordinator.isVfoxReady {
                Button {
                    Task { await coordinator.installVfoxViaHomebrew() }
                } label: {
                    Label(
                        String(localized: "onboarding.vfox.install_button", defaultValue: "Install vfox via Homebrew"),
                        systemImage: "arrow.down.circle"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    coordinator.isPerformingAction || !coordinator.isHomebrewReady || isCleaningManagedData)
            }
        }
    }

    private var shellSetupStageView: some View {
        VStack(alignment: .leading, spacing: 14) {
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
                VStack(alignment: .leading, spacing: 6) {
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
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        String(
                            localized: "onboarding.shell.symlink_warning",
                            defaultValue:
                                "Your target .zshrc is a symbolic link pointing to \(coordinator.targetZshrcSymlinkDestination ?? "another file"). Confirm below to update the symlink target safely."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)

                    Toggle(
                        String(
                            localized: "onboarding.shell.allow_symlink_toggle",
                            defaultValue: "Allow updating the resolved dotfiles symlink target"
                        ),
                        isOn: $coordinator.allowSymlinkTargetWrite
                    )
                }
                .padding(10)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let preview = coordinator.zshrcDiffPreview, preview.hasChanges {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "onboarding.shell.diff_heading", defaultValue: "Proposed .zshrc Change Preview")
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    ScrollView {
                        Text(preview.unifiedDiff)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 110)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
            }

            Button {
                Task { await coordinator.applyShellAndRecommendedDefaults() }
            } label: {
                Label(
                    String(localized: "onboarding.shell.apply_button", defaultValue: "Apply Configuration"),
                    systemImage: "checkmark.circle"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .disabled(coordinator.isPerformingAction || isCleaningManagedData)
        }
    }

    private var summaryStageView: some View {
        VStack(alignment: .leading, spacing: 14) {
            stageHeading(
                title: String(localized: "onboarding.summary.title", defaultValue: "Ready to Use CmdRack"),
                subtitle: String(
                    localized: "onboarding.summary.subtitle",
                    defaultValue:
                        "Review your verified environment status. You can re-run this wizard anytime from Settings."
                )
            )

            VStack(alignment: .leading, spacing: 10) {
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
            .padding(14)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    // MARK: - Footer Bar (Locked Accessibility Identifiers)

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                coordinator.skipOnboarding()
            } label: {
                Text(String(localized: "onboarding.action.skip", defaultValue: "Skip Setup"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("cmdrack.onboarding.skip")

            if coordinator.currentStage != .networkProbe {
                Button {
                    coordinator.previousStage()
                } label: {
                    Text(String(localized: "common.back", defaultValue: "Back"))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
            }

            Spacer()

            Button {
                Task { await coordinator.retryCurrentStageProbe() }
            } label: {
                Label(
                    String(localized: "onboarding.action.retry", defaultValue: "Re-check"),
                    systemImage: "arrow.clockwise"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .disabled(coordinator.isProbing)
            .accessibilityIdentifier("cmdrack.onboarding.retry")

            if coordinator.currentStage == .summary {
                Button {
                    coordinator.finishOnboarding()
                } label: {
                    Text(String(localized: "onboarding.action.done", defaultValue: "Finish"))
                        .frame(minWidth: 84, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("cmdrack.onboarding.done")
            } else {
                Button {
                    coordinator.advanceStage()
                } label: {
                    Text(String(localized: "onboarding.action.next", defaultValue: "Continue"))
                        .frame(minWidth: 84, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!coordinator.canAdvanceCurrentStage)
                .accessibilityIdentifier("cmdrack.onboarding.next")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Shared Helpers

    private func stageHeading(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func probeCheckRow(label: String, value: String, ok: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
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

    private func statusBanner(message: String, systemImage: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
            .green
        default:
            stage == coordinator.currentStage ? Color.accentColor : .secondary
        }
    }
}

#Preview {
    OnboardingSheetView()
        .environment(AppState.preview())
}

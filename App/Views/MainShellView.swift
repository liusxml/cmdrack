import RackCore
import SwiftUI

struct MainShellView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var state = appState
        @Bindable var errorCenter = appState.errorCenter

        NavigationSplitView {
            sidebarContent(selection: $state.selectedSection)
        } detail: {
            VStack(spacing: 0) {
                if !appState.isOnline {
                    offlineBanner
                }

                sectionView(for: appState.selectedSection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                TerminalDrawerView()
            }
            .navigationTitle(appState.selectedSection.title)
            .toolbar {
                shellToolbarItems
            }
        }
        .sheet(isPresented: $state.isOnboardingPresented) {
            OnboardingSheetView()
                .environment(appState)
                .onDisappear {
                    appState.onboardingCoordinator.handleSheetDismissed()
                }
        }
        .sheet(
            item: $state.pendingPlanReview,
            onDismiss: {
                appState.handlePlanSheetDismissed()
            }
        ) { presentedPlan in
            PlanReviewSheet(presentedPlan: presentedPlan)
                .environment(appState)
        }
        .sheet(item: $errorCenter.currentError) { presentedError in
            ErrorPresentationSheet(
                error: presentedError,
                onPrimaryAction: { action in
                    handleErrorRecoveryAction(action)
                },
                onRetry: {
                    let id = presentedError.id
                    Task { await appState.errorCenter.performRetry(for: id) }
                },
                onCopyDetails: {
                    appState.errorCenter.copyDiagnosticSummary(for: presentedError)
                },
                onDismiss: {
                    appState.errorCenter.dismiss()
                }
            )
        }
    }

    // MARK: - Sidebar Navigation

    private func sidebarContent(selection: Binding<SidebarSection>) -> some View {
        List(SidebarSection.allCases, selection: selection) { section in
            Label(section.title, systemImage: section.systemImage)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
                .tag(section)
                .accessibilityIdentifier(section.accessibilityID)
        }
        .navigationSplitViewColumnWidth(min: 196, ideal: 220, max: 260)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarStatusFooter
        }
    }

    private var sidebarStatusFooter: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 8) {
                Circle()
                    .fill(appState.isOnline ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(
                    appState.isOnline
                        ? String(localized: "shell.status.online", defaultValue: "Online")
                        : String(localized: "shell.status.offline", defaultValue: "Offline Mode")
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                Spacer()

                Text(
                    appState.viewMode == .advanced
                        ? String(localized: "settings.view_mode.advanced", defaultValue: "Advanced")
                        : String(localized: "settings.view_mode.recommended", defaultValue: "Recommended")
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Offline Banner

    private var offlineBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
            Text(
                String(
                    localized: "shell.offline_banner.message",
                    defaultValue:
                        "Network or proxy unreachable. Local catalog search and installed management remain available."
                )
            )
            .font(.callout)
            .lineLimit(2)

            Spacer()

            Button {
                openSettings()
            } label: {
                Text(String(localized: "shell.offline_banner.proxy_settings", defaultValue: "Proxy Settings"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }

    // MARK: - Section Router (PR 4.2 & PR 4.3 Swap Target)

    @ViewBuilder
    private func sectionView(for section: SidebarSection) -> some View {
        switch section {
        case .overview:
            SectionPlaceholderView(section: .overview)
        case .brew:
            SectionPlaceholderView(section: .brew)
        case .vfox:
            SectionPlaceholderView(section: .vfox)
        case .quickLaunch:
            SectionPlaceholderView(section: .quickLaunch)
        case .terminal:
            SectionPlaceholderView(section: .terminal)
        case .aiMCP:
            SectionPlaceholderView(section: .aiMCP)
        }
    }

    // MARK: - Toolbar Chrome (Inherits macOS 26 Liquid Glass Automatically)

    @ToolbarContentBuilder
    private var shellToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let activeLabel = appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription {
                Button {
                    appState.expandAndFocusTerminalDrawer()
                } label: {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(activeLabel)
                            .lineLimit(1)
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .help(String(localized: "shell.toolbar.active_task_help", defaultValue: "Show active task output"))
            }

            Button {
                appState.requestRefresh()
            } label: {
                Label(
                    String(localized: "shell.toolbar.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise"
                )
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
            }
            .help(String(localized: "shell.toolbar.refresh_help", defaultValue: "Refresh current section (⌘R)"))

            Button {
                appState.toggleQuickLauncher()
            } label: {
                Label(
                    String(localized: "shell.toolbar.quick_launch", defaultValue: "Quick Launch"),
                    systemImage: "bolt.circle"
                )
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
            }
            .help(String(localized: "shell.toolbar.quick_launch_help", defaultValue: "Open Quick Launcher"))

            Button {
                appState.toggleTerminalDrawer()
            } label: {
                Label(
                    String(localized: "shell.toolbar.terminal", defaultValue: "Terminal"),
                    systemImage: appState.isTerminalDrawerExpanded ? "rectangle.bottomhalf.inset.filled" : "terminal"
                )
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
            }
            .help(String(localized: "shell.toolbar.terminal_help", defaultValue: "Toggle Terminal Drawer"))
            .accessibilityIdentifier("cmdrack.toolbar.drawer")
        }
    }

    // MARK: - Error Recovery Dispatch

    private func handleErrorRecoveryAction(_ action: ErrorRecoveryActionKind) {
        appState.errorCenter.dismiss()
        switch action {
        case .openSettings:
            openSettings()
        case .openOnboarding:
            appState.presentOnboarding()
        case .openTerminalDrawer:
            appState.expandAndFocusTerminalDrawer()
        case let .openSection(section):
            appState.selectedSection = section
        case .retry:
            break
        }
    }
}

/// Clean host placeholder for modules 1–6 until PR 4.2 and PR 4.3 mount their full feature views.
private struct SectionPlaceholderView: View {
    @Environment(AppState.self) private var appState
    let section: SidebarSection

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: section.systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(section.title)
                .font(.title2.weight(.semibold))

            Text(section.subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)

            Text(
                String(
                    localized: "shell.subtitle",
                    defaultValue: "CmdRack v\(RackCoreInfo.version) — Apple Silicon macOS Native Platform"
                )
            )
            .font(.caption)
            .foregroundStyle(.tertiary)

            HStack(spacing: 10) {
                Button {
                    appState.presentOnboarding()
                } label: {
                    Label(
                        String(localized: "shell.placeholder.open_setup", defaultValue: "Environment Setup"),
                        systemImage: "wand.and.stars"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }

                Button {
                    appState.toggleQuickLauncher()
                } label: {
                    Label(
                        String(localized: "shell.placeholder.open_launcher", defaultValue: "Open Quick Launcher"),
                        systemImage: "bolt.circle"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
            }
            .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview {
    MainShellView()
        .environment(AppState.preview())
}

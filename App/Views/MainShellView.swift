import RackCore
import SwiftUI

struct MainShellView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings

    @State private var detailContainerHeight: CGFloat = 0

    var body: some View {
        @Bindable var state = appState
        @Bindable var errorCenter = appState.errorCenter

        NavigationSplitView {
            MainShellSidebar(
                selection: $state.selectedSection,
                badges: appState.sidebarBadges,
                isOnline: appState.isOnline,
                viewMode: appState.viewMode,
                onOpenSettings: { openSettings() }
            )
        } detail: {
            VStack(spacing: 0) {
                if !appState.isOnline {
                    RackInlineBanner(
                        severity: .warning,
                        style: .topStrip,
                        message: String(
                            localized: "shell.offline_banner.message",
                            defaultValue:
                                "Network or proxy unreachable. Local catalog search and installed management remain available."
                        ),
                        symbolName: "wifi.exclamationmark",
                        actionTitle: String(
                            localized: "shell.offline_banner.proxy_settings",
                            defaultValue: "Proxy Settings"
                        ),
                        onAction: { openSettings() }
                    )
                }

                sectionView(for: appState.selectedSection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                TerminalDrawerView(availableDetailHeight: detailContainerHeight)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                detailContainerHeight = newHeight
            }
            .navigationTitle(appState.selectedSection.title)
            .navigationSubtitle(navigationSubtitle)
            .toolbar {
                shellToolbarItems
            }
        }
        .frame(minWidth: 920, minHeight: 620)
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
        .alert(
            String(
                localized: "brew.self_upgrade.title",
                defaultValue: "Quit CmdRack to Upgrade"
            ),
            isPresented: $state.isSelfUpgradeAlertPresented
        ) {
            Button(String(localized: "brew.self_upgrade.copy", defaultValue: "Copy Command")) {
                appState.copySelfUpgradeCommand(andQuit: false)
            }
            Button(String(localized: "brew.self_upgrade.copy_and_quit", defaultValue: "Copy Command & Quit")) {
                appState.copySelfUpgradeCommand(andQuit: true)
            }
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) {}
        } message: {
            Text(
                String(
                    localized: "brew.self_upgrade.message",
                    defaultValue:
                        "In-place upgrade of CmdRack is blocked to avoid terminating the running app. Quit CmdRack and run:\n\(state.pendingSelfUpgradeCommand)"
                )
            )
        }
    }

    // MARK: - Window Navigation Subtitle

    private var navigationSubtitle: String {
        switch appState.selectedSection {
        case .overview:
            if let updatedAt = appState.workspaceStores.overview.lastUpdatedAt {
                return String(
                    localized: "overview.header.updated_at",
                    defaultValue: "Last checked \(updatedAt.formatted(date: .omitted, time: .shortened))",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "overview.header.subtitle",
                defaultValue: "Read-only status across Homebrew, vfox, security checks, and Zsh startup order.",
                table: "CoreViews"
            )
        case .brew:
            let brewStore = appState.workspaceStores.brew
            if let duration = brewStore.lastSearchDurationMS, !brewStore.searchQuery.isEmpty {
                return String(
                    localized: "brew.meta.search_latency",
                    defaultValue: "\(brewStore.results.count) results · \(duration) ms",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "brew.meta.counts",
                defaultValue: "\(brewStore.installedCount) installed · \(brewStore.totalCatalogCount) indexed",
                table: "CoreViews"
            )
        case .vfox:
            let vfoxStore = appState.workspaceStores.vfox
            return String(
                localized: "vfox.meta.counts",
                defaultValue: "\(vfoxStore.installedPluginCount) installed · \(vfoxStore.totalPluginCount) plugins",
                table: "CoreViews"
            )
        case .quickLaunch:
            let quickLaunchStore = appState.workspaceStores.quickLaunch
            return String(
                localized: "quicklaunch.meta.counts",
                defaultValue:
                    "\(quickLaunchStore.aliases.count) aliases · \(quickLaunchStore.syncedToTerminalCount) synced to Zsh",
                table: "AuxViews"
            )
        case .terminal:
            let terminalStore = appState.workspaceStores.terminal
            if terminalStore.managedShellHasPendingChanges {
                return String(
                    localized: "terminal.meta.pending_sync",
                    defaultValue: "Unsynced shell.zsh changes",
                    table: "AuxViews"
                )
            }
            if terminalStore.scanResult?.initOrderStatus == .optimal {
                return String(
                    localized: "terminal.meta.optimal",
                    defaultValue: "Zsh startup order optimal",
                    table: "AuxViews"
                )
            }
            return String(
                localized: "terminal.meta.managed",
                defaultValue: "Managed Zsh & CLI presets",
                table: "AuxViews"
            )
        case .aiMCP:
            let aiMCPStore = appState.workspaceStores.aiMCP
            if aiMCPStore.auditReport.entries.isEmpty && aiMCPStore.auditLogEntries.isEmpty {
                return String(
                    localized: "mcp.meta.dual_track",
                    defaultValue: "Dual-track CLI & read-only MCP",
                    table: "AuxViews"
                )
            }
            return String(
                localized: "mcp.meta.counts",
                defaultValue:
                    "\(aiMCPStore.auditReport.entries.count) clients audited · \(aiMCPStore.auditLogEntries.count) log entries",
                table: "AuxViews"
            )
        }
    }

    // MARK: - Section Router (Stable `cmdrack.section.*` Accessibility Landmarks)

    @ViewBuilder
    private func sectionView(for section: SidebarSection) -> some View {
        switch section {
        case .overview:
            OverviewView(store: appState.workspaceStores.overview)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        case .brew:
            BrewCenterView(store: appState.workspaceStores.brew)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        case .vfox:
            VfoxCenterView(store: appState.workspaceStores.vfox)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        case .quickLaunch:
            QuickLaunchView(store: appState.workspaceStores.quickLaunch)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        case .terminal:
            TerminalToolsView(store: appState.workspaceStores.terminal)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        case .aiMCP:
            AIMCPView(store: appState.workspaceStores.aiMCP)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(section.sectionAccessibilityID)
        }
    }

    // MARK: - Single-Layer Context + Global Window Toolbar

    @ToolbarContentBuilder
    private var shellToolbarItems: some ToolbarContent {
        sectionContextToolbarItems
        ToolbarSpacer(.fixed, placement: .primaryAction)
        globalToolbarItems
    }

    @ToolbarContentBuilder
    private var sectionContextToolbarItems: some ToolbarContent {
        switch appState.selectedSection {
        case .overview:
            overviewToolbarItems
        case .brew:
            brewToolbarItems
        case .vfox:
            vfoxToolbarItems
        case .quickLaunch:
            quickLaunchToolbarItems
        case .terminal:
            terminalToolbarItems
        case .aiMCP:
            aiMCPToolbarItems
        }
    }

    @ToolbarContentBuilder
    private var overviewToolbarItems: some ToolbarContent {
        let overviewStore = appState.workspaceStores.overview

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                Task { await overviewStore.runDoctorDiagnostics() }
            } label: {
                ShellProgressLabel(
                    title: String(
                        localized: "overview.action.run_doctor",
                        defaultValue: "Run Doctor",
                        table: "CoreViews"
                    ),
                    systemImage: "stethoscope",
                    isProgressing: overviewStore.isRunningDoctor
                )
            }
            .disabled(overviewStore.isRunningDoctor)
            .accessibilityIdentifier("cmdrack.overview.runDiagnostics")
        }

        ShellPriorityToolbarItem(priority: .low) {
            Button {
                appState.presentOnboarding()
            } label: {
                Label(
                    String(
                        localized: "overview.action.setup_wizard",
                        defaultValue: "Setup Wizard",
                        table: "CoreViews"
                    ),
                    systemImage: "wand.and.stars"
                )
            }
            .accessibilityIdentifier("cmdrack.overview.openOnboarding")
        }
    }

    @ToolbarContentBuilder
    private var brewToolbarItems: some ToolbarContent {
        let brewStore = appState.workspaceStores.brew

        ShellPriorityToolbarItem(priority: .automatic) {
            Button {
                Task { await brewStore.syncCatalog(force: true) }
            } label: {
                ShellProgressLabel(
                    title: String(
                        localized: "brew.action.sync_catalog",
                        defaultValue: "Sync Catalog",
                        table: "CoreViews"
                    ),
                    systemImage: "arrow.triangle.2.circlepath",
                    isProgressing: brewStore.isSyncingCatalog
                )
            }
            .disabled(brewStore.isSyncingCatalog)
            .accessibilityIdentifier("cmdrack.brew.syncCatalog")
        }

        ShellPriorityToolbarItem(priority: .low) {
            Menu {
                Button {
                    brewStore.openMaintenanceSheet()
                } label: {
                    Label(
                        String(
                            localized: "brew.action.maintenance",
                            defaultValue: "Maintenance…",
                            table: "CoreViews"
                        ),
                        systemImage: "sparkles"
                    )
                }
                .disabled(brewStore.isRunningMaintenance || appState.hasActiveWriteTask)
                .accessibilityIdentifier("cmdrack.brew.maintenance")

                Button {
                    brewStore.loadBrewEnvSettings()
                    brewStore.isEnvSettingsPresented = true
                } label: {
                    Label(
                        String(
                            localized: "brew.action.env_settings",
                            defaultValue: "brew.env",
                            table: "CoreViews"
                        ),
                        systemImage: "slider.horizontal.3"
                    )
                }
                .accessibilityIdentifier("cmdrack.brew.envSettings")
            } label: {
                Label(
                    String(
                        localized: "brew.action.more",
                        defaultValue: "More Actions",
                        table: "CoreViews"
                    ),
                    systemImage: "ellipsis.circle"
                )
            }
            .accessibilityIdentifier("cmdrack.brew.toolsMenu")
        }

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                appState.toggleBrewInspector()
            } label: {
                Label(
                    String(
                        localized: "brew.action.toggle_inspector",
                        defaultValue: "Toggle Inspector",
                        table: "CoreViews"
                    ),
                    systemImage: "sidebar.right"
                )
            }
            .help(
                String(
                    localized: "brew.action.toggle_inspector",
                    defaultValue: "Toggle Inspector",
                    table: "CoreViews"
                )
            )
            .accessibilityIdentifier("cmdrack.brew.toggleInspector")
        }
    }

    @ToolbarContentBuilder
    private var vfoxToolbarItems: some ToolbarContent {
        let vfoxStore = appState.workspaceStores.vfox

        ShellPriorityToolbarItem(priority: .automatic) {
            Button {
                Task { await vfoxStore.syncPluginCatalog() }
            } label: {
                ShellProgressLabel(
                    title: String(
                        localized: "vfox.action.sync_registry",
                        defaultValue: "Sync Registry",
                        table: "CoreViews"
                    ),
                    systemImage: "arrow.triangle.2.circlepath",
                    isProgressing: vfoxStore.isSyncingRegistry
                )
            }
            .disabled(vfoxStore.isSyncingRegistry)
            .accessibilityIdentifier("cmdrack.vfox.syncRegistry")
        }

        ShellPriorityToolbarItem(priority: .low) {
            Menu {
                Button {
                    Task { await vfoxStore.updateAllPlugins() }
                } label: {
                    Label(
                        String(
                            localized: "vfox.action.update_all_plugins",
                            defaultValue: "Update All Plugins",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.triangle.2.circlepath.circle"
                    )
                }
                .disabled(
                    vfoxStore.isUpdatingPlugins
                        || vfoxStore.installedPluginCount == 0
                        || appState.hasActiveWriteTask
                )
                .accessibilityIdentifier("cmdrack.vfox.updateAllPlugins")

                Divider()

                Button {
                    vfoxStore.isVfoxConfigSheetPresented = true
                    Task { await vfoxStore.loadVfoxConfig() }
                } label: {
                    Label(
                        String(
                            localized: "vfox.action.config",
                            defaultValue: "vfox Config…",
                            table: "CoreViews"
                        ),
                        systemImage: "slider.horizontal.3"
                    )
                }
                .accessibilityIdentifier("cmdrack.vfox.config")

                if appState.viewMode == .advanced {
                    Button {
                        vfoxStore.customPluginAlias = ""
                        vfoxStore.customPluginSourceURLText = ""
                        vfoxStore.isCustomPluginSheetPresented = true
                    } label: {
                        Label(
                            String(
                                localized: "vfox.action.custom_plugin",
                                defaultValue: "Custom Source…",
                                table: "CoreViews"
                            ),
                            systemImage: "plus.circle"
                        )
                    }
                    .accessibilityIdentifier("cmdrack.vfox.customSource")
                }
            } label: {
                Label(
                    String(
                        localized: "brew.action.more",
                        defaultValue: "More Actions",
                        table: "CoreViews"
                    ),
                    systemImage: "ellipsis.circle"
                )
            }
            .accessibilityIdentifier("cmdrack.vfox.toolsMenu")
        }
    }

    @ToolbarContentBuilder
    private var quickLaunchToolbarItems: some ToolbarContent {
        let quickLaunchStore = appState.workspaceStores.quickLaunch

        ShellPriorityToolbarItem(priority: .low) {
            Button {
                openSettings()
            } label: {
                Label(
                    quickLaunchStore.shortcutHint,
                    systemImage: appState.isQuickLaunchEnabled ? "keyboard" : "keyboard.badge.ellipsis"
                )
            }
            .help(
                String(
                    localized: "quicklaunch.hotkey.help",
                    defaultValue: "Open Settings to customize or disable the global Quick Launcher shortcut",
                    table: "AuxViews"
                )
            )
        }

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                quickLaunchStore.openAddSheet()
            } label: {
                Label(
                    String(
                        localized: "quicklaunch.action.add_alias",
                        defaultValue: "Add Alias…",
                        table: "AuxViews"
                    ),
                    systemImage: "plus"
                )
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("cmdrack.quicklaunch.add")
        }
    }

    @ToolbarContentBuilder
    private var terminalToolbarItems: some ToolbarContent {
        let terminalStore = appState.workspaceStores.terminal

        ShellPriorityToolbarItem(priority: .low) {
            if terminalStore.scanResult?.hasManagedFence == true {
                Button {
                    terminalStore.requestFenceConfirmation(kind: .remove)
                } label: {
                    Label(
                        String(
                            localized: "terminal.action.remove_fence",
                            defaultValue: "Remove .zshrc Fence…",
                            table: "AuxViews"
                        ),
                        systemImage: "minus.circle"
                    )
                }
                .accessibilityIdentifier("cmdrack.terminal.removeFence")
            } else {
                Button {
                    terminalStore.requestFenceConfirmation(kind: .apply)
                } label: {
                    Label(
                        String(
                            localized: "terminal.action.apply_fence",
                            defaultValue: "Apply .zshrc Fence…",
                            table: "AuxViews"
                        ),
                        systemImage: "plus.rectangle.on.rectangle"
                    )
                }
                .accessibilityIdentifier("cmdrack.terminal.applyFence")
            }
        }

        ShellPriorityToolbarItem(priority: .high) {
            if terminalStore.managedShellHasPendingChanges {
                Button {
                    Task { await terminalStore.syncManagedShellNow() }
                } label: {
                    ShellProgressLabel(
                        title: String(
                            localized: "terminal.action.sync_shell",
                            defaultValue: "Sync shell.zsh",
                            table: "AuxViews"
                        ),
                        systemImage: "checkmark.shield",
                        isProgressing: terminalStore.isSavingShell
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(terminalStore.isSavingShell)
                .accessibilityIdentifier("cmdrack.terminal.save")
            } else {
                Button {
                    Task { await terminalStore.syncManagedShellNow() }
                } label: {
                    ShellProgressLabel(
                        title: String(
                            localized: "terminal.action.sync_shell",
                            defaultValue: "Sync shell.zsh",
                            table: "AuxViews"
                        ),
                        systemImage: "checkmark.shield",
                        isProgressing: terminalStore.isSavingShell
                    )
                }
                .disabled(terminalStore.isSavingShell)
                .accessibilityIdentifier("cmdrack.terminal.save")
            }
        }
    }

    @ToolbarContentBuilder
    private var aiMCPToolbarItems: some ToolbarContent {
        let aiMCPStore = appState.workspaceStores.aiMCP

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                aiMCPStore.requestSkillMarkdownExport()
            } label: {
                Label(
                    String(
                        localized: "mcp.action.export_skill",
                        defaultValue: "Export SKILL.md…",
                        table: "AuxViews"
                    ),
                    systemImage: "square.and.arrow.up"
                )
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("cmdrack.mcp.exportSkill")
        }
    }

    @ToolbarContentBuilder
    private var globalToolbarItems: some ToolbarContent {
        if let activeLabel = appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription,
            !appState.isTerminalDrawerExpanded
        {
            ShellPriorityToolbarItem(priority: .high) {
                Button {
                    appState.expandAndFocusTerminalDrawer()
                } label: {
                    HStack(spacing: RackSpacing.xxs) {
                        ProgressView()
                            .controlSize(.small)
                        Text(activeLabel)
                            .lineLimit(1)
                    }
                }
                .help(String(localized: "shell.toolbar.active_task_help", defaultValue: "Show active task output"))
            }
        }

        ShellPriorityToolbarItem(priority: .automatic) {
            Button {
                appState.requestRefresh()
            } label: {
                Label(
                    String(localized: "shell.toolbar.refresh", defaultValue: "Refresh"),
                    systemImage: "arrow.clockwise"
                )
            }
            .help(String(localized: "shell.toolbar.refresh_help", defaultValue: "Refresh current section (⌘R)"))
        }

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                appState.toggleQuickLauncher()
            } label: {
                Label(
                    String(localized: "shell.toolbar.quick_launch", defaultValue: "Quick Launch"),
                    systemImage: "bolt.circle"
                )
            }
            .help(String(localized: "shell.toolbar.quick_launch_help", defaultValue: "Open Quick Launcher"))
            .accessibilityIdentifier("cmdrack.quicklaunch.testLauncher")
        }

        ShellPriorityToolbarItem(priority: .high) {
            Button {
                appState.toggleTerminalDrawer()
            } label: {
                Label(
                    String(localized: "shell.toolbar.terminal", defaultValue: "Terminal"),
                    systemImage: appState.isTerminalDrawerExpanded ? "rectangle.bottomhalf.inset.filled" : "terminal"
                )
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

// MARK: - Grouped Sidebar Subviews

private struct MainShellSidebar: View {
    @Binding var selection: SidebarSection
    let badges: SidebarBadgesSnapshot
    let isOnline: Bool
    let viewMode: UIViewMode
    let onOpenSettings: () -> Void

    var body: some View {
        List(selection: $selection) {
            MainShellSidebarRow(section: .overview, isSelected: selection == .overview, badges: badges)

            Section(String(localized: "nav.group.engines", defaultValue: "Engines")) {
                MainShellSidebarRow(section: .brew, isSelected: selection == .brew, badges: badges)
                MainShellSidebarRow(section: .vfox, isSelected: selection == .vfox, badges: badges)
            }

            Section(String(localized: "nav.group.workspace", defaultValue: "Workspace")) {
                MainShellSidebarRow(section: .quickLaunch, isSelected: selection == .quickLaunch, badges: badges)
                MainShellSidebarRow(section: .terminal, isSelected: selection == .terminal, badges: badges)
                MainShellSidebarRow(section: .aiMCP, isSelected: selection == .aiMCP, badges: badges)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 240)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MainShellSidebarFooter(
                isOnline: isOnline,
                viewMode: viewMode,
                onOpenSettings: onOpenSettings
            )
        }
    }
}

private struct MainShellSidebarRow: View {
    @Environment(\.controlActiveState) private var controlActiveState

    let section: SidebarSection
    let isSelected: Bool
    let badges: SidebarBadgesSnapshot

    var body: some View {
        let badgeTint: Color = (isSelected && controlActiveState == .key) ? .white : RackSemanticColor.warning

        HStack(spacing: RackSpacing.xs) {
            Label(section.title, systemImage: section.systemImage)
                .lineLimit(1)

            Spacer(minLength: RackSpacing.xxs)

            if section == .overview, badges.hasOverviewWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(badgeTint)
                    .accessibilityLabel(
                        String(localized: "shell.sidebar.badge.warning", defaultValue: "Needs Attention")
                    )
            } else if section == .terminal, badges.hasPendingShellSync {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(badgeTint)
                    .accessibilityLabel(
                        String(localized: "shell.sidebar.badge.pending_sync", defaultValue: "Pending shell.zsh sync")
                    )
            } else if section == .aiMCP, badges.hasMCPAttention {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(badgeTint)
                    .accessibilityLabel(
                        String(localized: "shell.sidebar.badge.warning", defaultValue: "Needs Attention")
                    )
            }
        }
        .badge(section == .brew ? badges.outdatedBrewCount : 0)
        .tag(section)
        .accessibilityIdentifier(section.accessibilityID)
    }
}

private struct MainShellSidebarFooter: View {
    let isOnline: Bool
    let viewMode: UIViewMode
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: RackSpacing.xs) {
                HStack(spacing: RackSpacing.xxs) {
                    Image(systemName: isOnline ? "wifi" : "wifi.slash")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isOnline ? Color.secondary : RackSemanticColor.warning)
                        .accessibilityHidden(true)
                    Text(
                        isOnline
                            ? String(localized: "shell.status.online", defaultValue: "Online")
                            : String(localized: "shell.status.offline", defaultValue: "Offline Mode")
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isOnline ? .secondary : .primary)
                    .lineLimit(1)
                }

                Spacer(minLength: RackSpacing.xxs)

                Button(action: onOpenSettings) {
                    RackStatusBadge(
                        viewMode == .advanced
                            ? String(localized: "settings.view_mode.advanced", defaultValue: "Advanced")
                            : String(localized: "settings.view_mode.recommended", defaultValue: "Recommended"),
                        tone: .neutral,
                        systemImage: viewMode == .advanced ? "slider.horizontal.3" : "sparkles"
                    )
                    .rackTouchHitTarget()
                }
                .buttonStyle(RackPlainPressButtonStyle())
                .help(String(localized: "shell.sidebar.mode_help", defaultValue: "Open Settings"))
            }
            .padding(.horizontal, RackSpacing.sm)
            .frame(minHeight: 36)
        }
    }
}

// MARK: - Progressive macOS 26.1+ Toolbar Visibility Priority

private struct ShellProgressLabel: View {
    let title: String
    let systemImage: String
    let isProgressing: Bool

    var body: some View {
        if isProgressing {
            HStack(spacing: RackSpacing.xxs) {
                ProgressView()
                    .controlSize(.small)
                Text(title)
            }
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

private enum ShellToolbarPriority {
    case automatic
    case high
    case low
}

private struct ShellPriorityToolbarItem<Content: View>: ToolbarContent {
    let placement: ToolbarItemPlacement
    let priority: ShellToolbarPriority
    @ViewBuilder let content: () -> Content

    init(
        placement: ToolbarItemPlacement = .primaryAction,
        priority: ShellToolbarPriority = .automatic,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.placement = placement
        self.priority = priority
        self.content = content
    }

    var body: some ToolbarContent {
        if #available(macOS 26.1, *) {
            ToolbarItem(placement: placement) {
                content()
            }
            .visibilityPriority(resolvedPriority)
        } else {
            ToolbarItem(placement: placement) {
                content()
            }
        }
    }

    @available(macOS 26.1, *)
    private var resolvedPriority: ToolbarItemVisibilityPriority {
        switch priority {
        case .automatic: .automatic
        case .high: .high
        case .low: .low
        }
    }
}

#Preview("Main Shell — Light (1160×760)") {
    MainShellView()
        .environment(AppState.preview())
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("Main Shell — Dark (1160×760)") {
    MainShellView()
        .environment(AppState.preview())
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("Main Shell — Narrow (920×620)") {
    MainShellView()
        .environment(AppState.preview())
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}

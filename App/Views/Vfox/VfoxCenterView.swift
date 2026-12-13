import RackCore
import SwiftUI
import UniformTypeIdentifiers

/// Composition root for `SDKs · vfox`.
///
/// Preserves a non-collapsible `HSplitView` (`220–280 pt` native plugin `List(selection:)` +
/// `minWidth: 440 pt` single-scroll workbench) so installed matrices, `.vfox.toml` scope binding,
/// and cached remote versions share one scroll axis with zero nested vertical `ScrollView`s.
struct VfoxCenterView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings

    @Bindable var store: VfoxStore
    @FocusState private var isPluginSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let statusMessage = store.statusMessage {
                RackInlineBanner(
                    severity: .info,
                    style: .topStrip,
                    message: statusMessage,
                    onDismiss: { store.dismissStatusMessage() }
                )
            }

            HSplitView {
                VfoxPluginListPane(
                    store: store,
                    isAppWriteTaskActive: appState.hasActiveWriteTask
                )
                .frame(minWidth: 220, idealWidth: 250, maxWidth: 280, maxHeight: .infinity)

                sdkWorkbenchPane
                    .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .searchable(
            text: $store.pluginSearchQuery,
            placement: .toolbar,
            prompt: Text(
                String(
                    localized: "vfox.search.placeholder",
                    defaultValue: "Filter vfox language plugins (⌘F)…",
                    table: "CoreViews"
                )
            )
        )
        .searchFocused($isPluginSearchFocused)
        .searchPresentationToolbarBehavior(.avoidHidingContent)
        .fileImporter(
            isPresented: $store.isProjectImporterPresented,
            allowedContentTypes: [.folder]
        ) { result in
            Task { await store.handleProjectDirectoryImport(result) }
        }
        .task {
            await store.activate(with: appState)
        }
        .onAppear {
            store.consumePendingPluginSelection()
        }
        .rackSectionTriggers(
            appState: appState,
            section: .vfox,
            onRefresh: { await store.refreshAll() },
            onSearchFocus: { isPluginSearchFocused = true },
            onForegroundRefresh: { await store.refreshAll() }
        )
        .sheet(isPresented: $store.isVfoxConfigSheetPresented) {
            VfoxConfigSettingsSheet(
                store: store,
                viewMode: appState.viewMode,
                onOpenAppSettings: {
                    store.isVfoxConfigSheetPresented = false
                    openSettings()
                }
            )
        }
        .sheet(isPresented: $store.isCustomPluginSheetPresented) {
            VfoxCustomPluginSheet(store: store)
        }
    }

    // MARK: - Right-Hand Single-Scroll SDK Workbench

    @ViewBuilder
    private var sdkWorkbenchPane: some View {
        if let pluginRow = store.selectedPluginRow {
            ScrollView {
                VStack(alignment: .leading, spacing: RackSpacing.md) {
                    VfoxPluginHeader(
                        pluginRow: pluginRow,
                        onVerifyInTerminal: {
                            Task { await store.verifySelectedPluginInNewTerminal() }
                        },
                        onRefreshVersions: {
                            store.loadVersionsIfInstalled(forceRefresh: true)
                        },
                        onCopyPluginName: {
                            store.copyText(pluginRow.name)
                        }
                    )

                    if store.showNewTerminalReminder {
                        let verifyCommand = VfoxService.verificationCommand(for: pluginRow.name)
                        RackInlineBanner(
                            severity: .info,
                            style: .insetCard,
                            title: store.lastChangedSummary,
                            message: String(
                                localized: "vfox.reminder.old_terminal",
                                defaultValue:
                                    "Existing terminal windows do not hot-reload PATH changes. Open a fresh Terminal to verify '\(verifyCommand)'.",
                                table: "CoreViews"
                            ),
                            actionTitle: String(
                                localized: "vfox.action.verify_now",
                                defaultValue: "Open Terminal",
                                table: "CoreViews"
                            ),
                            actionProminent: true,
                            onAction: {
                                Task { await store.verifySelectedPluginInNewTerminal() }
                            },
                            onDismiss: { store.dismissNewTerminalReminder() }
                        )
                    }

                    if let verifyMessage = store.lastVerificationMessage {
                        RackInlineBanner(
                            severity: .success,
                            style: .insetCard,
                            message: verifyMessage,
                            symbolName: "terminal",
                            onDismiss: { store.dismissVerificationMessage() }
                        )
                    }

                    if !pluginRow.isInstalled {
                        stageOneAddPluginCard(pluginRow)
                    } else {
                        Picker(
                            String(
                                localized: "vfox.tab.installed_project",
                                defaultValue: "Installed & Project",
                                table: "CoreViews"
                            ),
                            selection: $store.activeWorkspaceTab
                        ) {
                            ForEach(VfoxWorkspaceTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()

                        switch store.activeWorkspaceTab {
                        case .installedAndProject:
                            VfoxInstalledVersionsCard(
                                pluginRow: pluginRow,
                                selectedProjectURL: store.selectedProjectURL,
                                isBusy: store.isSwitchingVersion || appState.hasActiveWriteTask,
                                onSetGlobal: { version in
                                    Task { await store.setGlobalVersion(plugin: pluginRow.name, version: version) }
                                },
                                onBindProject: { version in
                                    Task { await store.bindProjectVersion(plugin: pluginRow.name, version: version) }
                                },
                                onCopyText: { store.copyText($0) },
                                onOpenAvailableVersions: {
                                    store.activeWorkspaceTab = .availableVersions
                                }
                            )

                            VfoxProjectScopeCard(
                                pluginRow: pluginRow,
                                selectedProjectURL: store.selectedProjectURL,
                                selectedRemoteVersion: store.selectedRemoteVersion,
                                recentProjects: store.recentProjects,
                                onChooseFolder: { store.requestProjectDirectoryPicker() },
                                onClearProject: {
                                    Task { await store.clearSelectedProject() }
                                },
                                onSelectRecent: { path in
                                    Task {
                                        await store.selectProjectDirectory(
                                            URL(fileURLWithPath: path, isDirectory: true)
                                        )
                                    }
                                },
                                onRemoveRecent: { path in
                                    Task { await store.removeRecentProject(path) }
                                },
                                onCopyPath: { store.copyText($0) }
                            )

                        case .availableVersions:
                            VfoxRemoteVersionsCard(
                                store: store,
                                pluginRow: pluginRow,
                                isAppWriteTaskActive: appState.hasActiveWriteTask,
                                onOpenTerminalTools: {
                                    appState.navigate(to: .terminal(focusSection: .environmentVariables))
                                },
                                onOpenSettings: { openSettings() }
                            )
                        }
                    }
                }
                .padding(RackSpacing.lg)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            RackEmptyStateView(
                title: String(
                    localized: "vfox.inspector.empty.title",
                    defaultValue: "Select a vfox Language Plugin",
                    table: "CoreViews"
                ),
                systemImage: "wrench.and.screwdriver",
                description: String(
                    localized: "vfox.inspector.empty.body",
                    defaultValue:
                        "Add plugins safely, install SDK versions, switch global or project .vfox.toml versions, and verify in a new Terminal.",
                    table: "CoreViews"
                )
            )
        }
    }

    // MARK: - Stage 1 Card (Two-Stage Lua Guard)

    private func stageOneAddPluginCard(_ pluginRow: VfoxPluginRowItem) -> some View {
        RackSectionCard(
            title: String(
                localized: "vfox.stage1.title",
                defaultValue: "Step 1 of 2: Add vfox Plugin First",
                table: "CoreViews"
            ),
            systemImage: "shield.lefthalf.filled",
            subtitle: String(
                localized: "vfox.stage1.body",
                defaultValue:
                    "CmdRack never executes Lua plugin hooks before installation. Add '\(pluginRow.name)' first to browse cached remote versions and install SDKs.",
                table: "CoreViews"
            )
        ) {
            HStack(spacing: RackSpacing.sm) {
                Button {
                    Task { await store.addSelectedPlugin() }
                } label: {
                    HStack(spacing: RackSpacing.xxs) {
                        if store.isAddingPlugin {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "plus.circle.fill")
                        }
                        Text(
                            String(
                                localized: "vfox.action.add_plugin",
                                defaultValue: "Add '\(pluginRow.name)' Plugin",
                                table: "CoreViews"
                            )
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(store.isAddingPlugin || appState.hasActiveWriteTask)
                .accessibilityIdentifier("cmdrack.vfox.addPlugin")

                Text("vfox add \(pluginRow.name)")
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}

#Preview("SDKs · vfox — Light (1160×760)") {
    let previewState = AppState.preview()
    previewState.selectedSection = .vfox
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("SDKs · vfox — Dark (1160×760)") {
    let previewState = AppState.preview()
    previewState.selectedSection = .vfox
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("SDKs · vfox — Narrow (920×620)") {
    let previewState = AppState.preview()
    previewState.selectedSection = .vfox
    return MainShellView()
        .environment(previewState)
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}

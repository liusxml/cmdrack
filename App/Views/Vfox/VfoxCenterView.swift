import RackCore
import SwiftUI

struct VfoxCenterView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var store = VfoxStore()
    @FocusState private var isPluginSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            topControlChrome
            Divider()
            splitWorkspace
        }
        .task {
            await store.start(with: appState)
        }
        .onAppear {
            store.consumePendingPluginSelection()
        }
        .onDisappear {
            store.stop()
        }
        .onChange(of: appState.searchFocusTrigger) { _, _ in
            isPluginSearchFocused = true
        }
        .onChange(of: appState.refreshTrigger) { _, _ in
            Task { await store.refreshAll() }
        }
        .onChange(of: appState.foregroundRefreshToken) { _, _ in
            Task { await store.refreshAll() }
        }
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

    // MARK: - Top Control Chrome (Liquid Glass on Control Layer Only)

    private var topControlChrome: some View {
        VStack(alignment: .leading, spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        TextField(
                            String(
                                localized: "vfox.search.placeholder",
                                defaultValue: "Filter vfox language plugins (⌘F)…",
                                table: "CoreViews"
                            ),
                            text: $store.pluginSearchQuery
                        )
                        .textFieldStyle(.plain)
                        .focused($isPluginSearchFocused)
                        .accessibilityIdentifier("cmdrack.vfox.search")

                        if !store.pluginSearchQuery.isEmpty {
                            Button {
                                store.pluginSearchQuery = ""
                                isPluginSearchFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                String(
                                    localized: "vfox.search.clear",
                                    defaultValue: "Clear plugin filter",
                                    table: "CoreViews"
                                )
                            )
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .frame(minHeight: 36)
                    .modifier(VfoxChromeSurfaceStyle(reduceTransparency: reduceTransparency))

                    Button {
                        Task { await store.syncPluginCatalog() }
                    } label: {
                        HStack(spacing: 6) {
                            if store.isSyncingRegistry {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(
                                String(
                                    localized: "vfox.action.sync_registry",
                                    defaultValue: "Sync Registry",
                                    table: "CoreViews"
                                )
                            )
                        }
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 36, minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSyncingRegistry)
                    .modifier(VfoxChromeSurfaceStyle(reduceTransparency: reduceTransparency))
                    .accessibilityIdentifier("cmdrack.vfox.syncRegistry")

                    if appState.viewMode == .advanced {
                        Button {
                            store.customPluginAlias = ""
                            store.customPluginSourceURLText = ""
                            store.isCustomPluginSheetPresented = true
                        } label: {
                            Label(
                                String(
                                    localized: "vfox.action.custom_plugin",
                                    defaultValue: "Custom Source",
                                    table: "CoreViews"
                                ),
                                systemImage: "plus.circle"
                            )
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 36, minHeight: 36)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(VfoxChromeSurfaceStyle(reduceTransparency: reduceTransparency))
                    }

                    Button {
                        store.isVfoxConfigSheetPresented = true
                        Task {
                            await store.loadVfoxConfig()
                        }
                    } label: {
                        Label(
                            String(
                                localized: "vfox.action.config",
                                defaultValue: "vfox Config",
                                table: "CoreViews"
                            ),
                            systemImage: "slider.horizontal.3"
                        )
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 36, minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(VfoxChromeSurfaceStyle(reduceTransparency: reduceTransparency))
                }
            }

            if let statusMessage = store.statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Main Split Workspace (Dense List + SDK Detail — Zero Liquid Glass on Content)

    private var splitWorkspace: some View {
        HSplitView {
            pluginCatalogPane
                .frame(minWidth: 260, idealWidth: 300, maxWidth: 380, maxHeight: .infinity)

            sdkWorkspacePane
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var pluginCatalogPane: some View {
        VStack(spacing: 0) {
            if let errorMessage = store.recoverableErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(10)
                .background(.orange.opacity(0.12))
                Divider()
            }

            if store.isLoading && store.pluginRows.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(
                        String(
                            localized: "vfox.loading.plugins",
                            defaultValue: "Loading vfox plugins and installed SDK matrix…",
                            table: "CoreViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.pluginRows.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text(
                        String(
                            localized: "vfox.empty.plugins.title",
                            defaultValue: "No vfox Plugins Found",
                            table: "CoreViews"
                        )
                    )
                    .font(.headline)

                    Text(
                        String(
                            localized: "vfox.empty.plugins.body",
                            defaultValue:
                                "Sync the official vfox plugin registry or clear your filter to browse supported SDKs.",
                            table: "CoreViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 240)

                    Button {
                        Task { await store.syncPluginCatalog() }
                    } label: {
                        Text(
                            String(
                                localized: "vfox.action.sync_registry",
                                defaultValue: "Sync Registry",
                                table: "CoreViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.pluginRows) { row in
                            pluginRowButton(row)
                        }
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func pluginRowButton(_ row: VfoxPluginRowItem) -> some View {
        let isSelected = store.selectedPluginName == row.name
        return Button {
            store.selectedPluginName = row.name
        } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: row.isInstalled ? "checkmark.circle.fill" : "plus.circle")
                    .foregroundStyle(row.isInstalled ? .green : .secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if row.localEntry?.isCustomSource == true {
                            Text(
                                String(
                                    localized: "vfox.badge.custom_source",
                                    defaultValue: "Custom",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.14), in: Capsule())
                        }
                    }

                    if !row.description.isEmpty {
                        Text(CredentialRedactor.sanitizeUntrustedText(row.description, maxLength: 90))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if let active = row.localEntry?.activeVersion, !active.isEmpty {
                    Text(active)
                        .font(.caption.monospaced().weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.12), in: Capsule())
                } else if row.isInstalled {
                    let count = row.localEntry?.installedVersions.count ?? 0
                    Text(
                        count > 0
                            ? "\(count)"
                            : String(
                                localized: "vfox.badge.plugin_added",
                                defaultValue: "Added",
                                table: "CoreViews"
                            )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cmdrack.vfox.plugin.\(row.name)")
    }

    // MARK: - Right-Hand SDK Detail & Lifecycle Workspace

    @ViewBuilder
    private var sdkWorkspacePane: some View {
        if let pluginRow = store.selectedPluginRow {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    pluginHeaderSection(pluginRow)

                    if store.showNewTerminalReminder {
                        newTerminalReminderBanner(pluginName: pluginRow.name)
                    }

                    if let verifyMessage = store.lastVerificationMessage {
                        Label(verifyMessage, systemImage: "terminal")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    if !pluginRow.isInstalled {
                        stageOneAddPluginCard(pluginRow)
                    } else {
                        installedMatrixCard(pluginRow)
                        projectBindingCard(pluginRow)
                        remoteVersionSelectorCard(pluginRow)
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text(
                    String(
                        localized: "vfox.inspector.empty.title",
                        defaultValue: "Select a vfox Language Plugin",
                        table: "CoreViews"
                    )
                )
                .font(.headline)

                Text(
                    String(
                        localized: "vfox.inspector.empty.body",
                        defaultValue:
                            "Add plugins safely, install SDK versions, switch global or project .vfox.toml versions, and verify in a new Terminal.",
                        table: "CoreViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func pluginHeaderSection(_ pluginRow: VfoxPluginRowItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(pluginRow.name)
                        .font(.title2.weight(.semibold))

                    if pluginRow.isInstalled {
                        Label(
                            String(
                                localized: "vfox.status.plugin_installed",
                                defaultValue: "Plugin Installed",
                                table: "CoreViews"
                            ),
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.green.opacity(0.14), in: Capsule())
                    } else {
                        Text(
                            String(
                                localized: "vfox.status.plugin_not_installed",
                                defaultValue: "Not Installed",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                    }
                }

                if !pluginRow.description.isEmpty {
                    Text(CredentialRedactor.sanitizeUntrustedText(pluginRow.description, maxLength: 240))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if !pluginRow.homepage.isEmpty {
                    if let url = validatedHTTPURL(from: pluginRow.homepage) {
                        Link(pluginRow.homepage, destination: url)
                            .font(.caption)
                    } else {
                        Text(CredentialRedactor.sanitizeUntrustedText(pluginRow.homepage, maxLength: 160))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            Spacer()

            if pluginRow.isInstalled {
                Button {
                    Task { await store.verifySelectedPluginInNewTerminal() }
                } label: {
                    Label(
                        String(
                            localized: "vfox.action.verify_terminal",
                            defaultValue: "Verify in New Terminal",
                            table: "CoreViews"
                        ),
                        systemImage: "terminal"
                    )
                    .font(.callout.weight(.medium))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.vfox.verifyTerminal")
            }
        }
    }

    private func newTerminalReminderBanner(pluginName: String) -> some View {
        let verifyCommand = VfoxService.verificationCommand(for: pluginName)
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                if let summary = store.lastChangedSummary {
                    Text(summary)
                        .font(.callout.weight(.semibold))
                }
                Text(
                    String(
                        localized: "vfox.reminder.old_terminal",
                        defaultValue:
                            "Existing terminal windows do not hot-reload PATH changes. Open a fresh Terminal to verify '\(verifyCommand)'.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                Task { await store.verifySelectedPluginInNewTerminal() }
            } label: {
                Text(
                    String(
                        localized: "vfox.action.verify_now",
                        defaultValue: "Open Terminal",
                        table: "CoreViews"
                    )
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Stage 1 Card: Two-Stage Plugin Addition (Zero Uninstalled Lua Execution)

    private func stageOneAddPluginCard(_ pluginRow: VfoxPluginRowItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        String(
                            localized: "vfox.stage1.title",
                            defaultValue: "Step 1 of 2: Add vfox Plugin First",
                            table: "CoreViews"
                        )
                    )
                    .font(.headline)

                    Text(
                        String(
                            localized: "vfox.stage1.body",
                            defaultValue:
                                "CmdRack never executes Lua plugin hooks before installation. Add '\(pluginRow.name)' first to browse cached remote versions and install SDKs.",
                            table: "CoreViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await store.addSelectedPlugin() }
                } label: {
                    HStack(spacing: 6) {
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
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isAddingPlugin || appState.hasActiveWriteTask)
                .accessibilityIdentifier("cmdrack.vfox.addPlugin")

                Text("vfox add \(pluginRow.name)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    // MARK: - Stage 2 Card A: Local Installed SDK Matrix

    private func installedMatrixCard(_ pluginRow: VfoxPluginRowItem) -> some View {
        let local = pluginRow.localEntry
        let installedVersions = local?.installedVersions ?? []

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    String(
                        localized: "vfox.matrix.title",
                        defaultValue: "Installed Local Versions",
                        table: "CoreViews"
                    )
                )
                .font(.headline)

                Spacer()

                if let active = local?.activeVersion, !active.isEmpty {
                    let scope = local?.activeScope ?? "global"
                    Label(
                        String(
                            localized: "vfox.matrix.active_badge",
                            defaultValue: "Active: \(active) (\(scope))",
                            table: "CoreViews"
                        ),
                        systemImage: "checkmark.seal.fill"
                    )
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.green.opacity(0.14), in: Capsule())
                }
            }

            if let required = local?.requiredVersion, !required.isEmpty {
                Text(
                    String(
                        localized: "vfox.matrix.required_hint",
                        defaultValue: "Project .vfox.toml requires: \(required)",
                        table: "CoreViews"
                    )
                )
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }

            if installedVersions.isEmpty {
                Text(
                    String(
                        localized: "vfox.matrix.empty",
                        defaultValue:
                            "No versions of '\(pluginRow.name)' are installed yet. Pick a remote version below — installing your first version automatically runs vfox use -g.",
                        table: "CoreViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 6) {
                    ForEach(installedVersions, id: \.self) { version in
                        installedVersionRow(
                            plugin: pluginRow.name,
                            version: version,
                            isActive: local?.activeVersion == version
                        )
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private func installedVersionRow(plugin: String, version: String, isActive: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isActive ? .green : .secondary)
                .accessibilityHidden(true)

            Text(version)
                .font(.callout.monospaced().weight(isActive ? .semibold : .regular))
                .textSelection(.enabled)

            if isActive {
                Text(
                    String(
                        localized: "vfox.badge.active",
                        defaultValue: "Active",
                        table: "CoreViews"
                    )
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.green.opacity(0.14), in: Capsule())
            }

            Spacer()

            Button {
                Task { await store.setGlobalVersion(plugin: plugin, version: version) }
            } label: {
                Text(
                    String(
                        localized: "vfox.action.use_global",
                        defaultValue: "Set Global (use -g)",
                        table: "CoreViews"
                    )
                )
                .font(.caption.weight(.medium))
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(store.isSwitchingVersion || appState.hasActiveWriteTask)
            .accessibilityIdentifier("cmdrack.vfox.useGlobal")

            if store.selectedProjectURL != nil {
                Button {
                    Task { await store.bindProjectVersion(plugin: plugin, version: version) }
                } label: {
                    Text(
                        String(
                            localized: "vfox.action.use_project",
                            defaultValue: "Bind Project (use -p)",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(store.isSwitchingVersion || appState.hasActiveWriteTask)
                .accessibilityIdentifier("cmdrack.vfox.useProject")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Stage 2 Card B: Project `.vfox.toml` Directory Picker & Recent Projects

    private func projectBindingCard(_ pluginRow: VfoxPluginRowItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "vfox.project.title",
                            defaultValue: "Project .vfox.toml Scope",
                            table: "CoreViews"
                        )
                    )
                    .font(.headline)

                    Text(
                        String(
                            localized: "vfox.project.subtitle",
                            defaultValue:
                                "Select a project folder to inspect active .vfox.toml constraints and bind versions with vfox use -p.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    store.chooseProjectDirectory()
                } label: {
                    Label(
                        String(
                            localized: "vfox.project.choose_folder",
                            defaultValue: "Choose Folder…",
                            table: "CoreViews"
                        ),
                        systemImage: "folder"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.vfox.chooseProject")
            }

            if let projectURL = store.selectedProjectURL {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(projectURL.path)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        Task { await store.clearSelectedProject() }
                    } label: {
                        Text(
                            String(
                                localized: "vfox.project.clear",
                                defaultValue: "Clear",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !store.recentProjects.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        String(
                            localized: "vfox.project.recent",
                            defaultValue: "Recent Projects",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                    ForEach(store.recentProjects.prefix(5), id: \.path) { recent in
                        HStack(spacing: 8) {
                            Button {
                                Task {
                                    await store.selectProjectDirectory(
                                        URL(fileURLWithPath: recent.path, isDirectory: true)
                                    )
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(
                                        systemName: store.selectedProjectURL?.path == recent.path
                                            ? "checkmark.circle.fill" : "clock"
                                    )
                                    .foregroundStyle(
                                        store.selectedProjectURL?.path == recent.path ? Color.accentColor : .secondary
                                    )
                                    Text(recent.path)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                }
                                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                                .padding(.horizontal, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                Task { await store.removeRecentProject(recent.path) }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                String(
                                    localized: "vfox.project.remove_recent",
                                    defaultValue: "Remove recent project",
                                    table: "CoreViews"
                                )
                            )
                        }
                        .background(
                            .quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }

            if let selectedVersion = store.selectedRemoteVersion,
                let local = pluginRow.localEntry,
                local.installedVersions.contains(selectedVersion),
                store.selectedProjectURL != nil
            {
                Text(
                    String(
                        localized: "vfox.project.ready_tip",
                        defaultValue:
                            "Click 'Bind Project (use -p)' on any installed version above to update .vfox.toml.",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    // MARK: - Stage 2 Card C: 12 h Cached Remote Version Selector

    private func remoteVersionSelectorCard(_ pluginRow: VfoxPluginRowItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "vfox.remote.title",
                            defaultValue: "Available Remote Versions (12 h Cache)",
                            table: "CoreViews"
                        )
                    )
                    .font(.headline)

                    remoteCacheSubtitle
                }

                Spacer()

                Button {
                    store.loadVersionsIfInstalled(forceRefresh: true)
                } label: {
                    HStack(spacing: 6) {
                        if store.isLoadingVersions {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(
                            String(
                                localized: "vfox.action.refresh_versions",
                                defaultValue: "Refresh Versions",
                                table: "CoreViews"
                            )
                        )
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(store.isLoadingVersions)
                .accessibilityIdentifier("cmdrack.vfox.refreshVersions")
            }

            if let rateLimit = store.rateLimitNotice {
                rateLimitedGuidanceBanner(notice: rateLimit)
            }

            if store.availableVersionsResult?.skippedBackgroundAutoRefresh == true {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Text(
                        String(
                            localized: "vfox.remote.custom_manual_only",
                            defaultValue:
                                "Background auto-refresh is disabled for custom --source plugins. Click 'Refresh Versions' to query manually.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let versionsError = store.versionsErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(versionsError)
                        .font(.caption)
                    Spacer()
                    Button {
                        store.loadVersionsIfInstalled(forceRefresh: true)
                    } label: {
                        Text(String(localized: "vfox.action.retry", defaultValue: "Retry", table: "CoreViews"))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 10) {
                TextField(
                    String(
                        localized: "vfox.remote.filter_placeholder",
                        defaultValue: "Filter version (e.g. 22, 3.13, LTS)…",
                        table: "CoreViews"
                    ),
                    text: $store.versionSearchQuery
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    Task { await store.installSelectedRemoteVersion() }
                } label: {
                    HStack(spacing: 6) {
                        if store.isInstallingVersion {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                        }
                        Text(installButtonLabel(pluginRow: pluginRow))
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    store.selectedRemoteVersion == nil
                        || store.isInstallingVersion
                        || appState.hasActiveWriteTask
                )
                .accessibilityIdentifier("cmdrack.vfox.installVersion")
            }

            if store.isLoadingVersions && store.filteredRemoteVersions.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        String(
                            localized: "vfox.remote.loading",
                            defaultValue: "Fetching remote versions via vfox plugin run --json --timeout 25s…",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else if store.filteredRemoteVersions.isEmpty {
                Text(
                    String(
                        localized: "vfox.remote.empty",
                        defaultValue: "No matching remote versions cached. Click 'Refresh Versions' to fetch.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.filteredRemoteVersions, id: \.version) { item in
                            remoteVersionRow(
                                item: item, installedVersions: pluginRow.localEntry?.installedVersions ?? [])
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 260)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var remoteCacheSubtitle: some View {
        if let result = store.availableVersionsResult {
            if let fetchedAt = result.fetchedAt {
                let relative = fetchedAt.formatted(.relative(presentation: .named))
                Text(
                    result.isStale
                        ? String(
                            localized: "vfox.remote.cache_stale",
                            defaultValue: "Showing stale cache from \(relative) (\(result.versions.count) versions)",
                            table: "CoreViews"
                        )
                        : (result.fromCache
                            ? String(
                                localized: "vfox.remote.cache_hit",
                                defaultValue: "Cached \(relative) · \(result.versions.count) versions",
                                table: "CoreViews"
                            )
                            : String(
                                localized: "vfox.remote.cache_live",
                                defaultValue: "Updated \(relative) · \(result.versions.count) versions",
                                table: "CoreViews"
                            ))
                )
                .font(.caption)
                .foregroundStyle(result.isStale ? .orange : .secondary)
            }
        } else {
            Text(
                String(
                    localized: "vfox.remote.subtitle_default",
                    defaultValue: "Single-Flight coalesced queries with 12-hour cache to prevent GitHub rate limits.",
                    table: "CoreViews"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func installButtonLabel(pluginRow: VfoxPluginRowItem) -> String {
        if let version = store.selectedRemoteVersion {
            let isFirst = pluginRow.localEntry?.installedVersions.isEmpty ?? true
            if isFirst {
                return String(
                    localized: "vfox.action.install_first",
                    defaultValue: "Install \(version) & Set Global",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "vfox.action.install_version",
                defaultValue: "Install \(version)",
                table: "CoreViews"
            )
        }
        return String(
            localized: "vfox.action.install_generic",
            defaultValue: "Install Version",
            table: "CoreViews"
        )
    }

    private func remoteVersionRow(item: VfoxAvailableVersionDTO, installedVersions: [String]) -> some View {
        let isSelected = store.selectedRemoteVersion == item.version
        let isInstalled = installedVersions.contains(item.version)

        return Button {
            store.selectedRemoteVersion = item.version
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)

                Text(item.version)
                    .font(.callout.monospaced().weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)

                if let note = item.note, !note.isEmpty {
                    Text(CredentialRedactor.sanitizeUntrustedText(note, maxLength: 60))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }

                if let additions = item.addition, !additions.isEmpty {
                    let names = additions.prefix(2).map(\.name).joined(separator: ", ")
                    Text("+\(names)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if isInstalled {
                    Text(
                        String(
                            localized: "vfox.badge.installed",
                            defaultValue: "Installed",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rateLimitedGuidanceBanner(notice: VfoxRateLimitNotice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hourglass.badge.exclamationmark")
                    .font(.title3)
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        String(
                            localized: "vfox.ratelimit.title",
                            defaultValue: "Upstream GitHub Rate Limit Reached (\(notice.source))",
                            table: "CoreViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                    if let retryAfter = notice.retryAfterSeconds {
                        Text(
                            String(
                                localized: "vfox.ratelimit.body_retry",
                                defaultValue:
                                    "Anonymous GitHub API requests are limited to 60/hour. Retry after ~\(retryAfter)s or export GITHUB_TOKEN in Terminal Tools to raise limits.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(
                            String(
                                localized: "vfox.ratelimit.body_generic",
                                defaultValue:
                                    "Anonymous GitHub API requests are limited to 60/hour. Configure GITHUB_TOKEN in Terminal Tools or check your proxy in Settings.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    appState.selectedSection = .terminal
                } label: {
                    Text(
                        String(
                            localized: "vfox.ratelimit.open_terminal_tools",
                            defaultValue: "Configure GITHUB_TOKEN in Terminal Tools",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)

                Button {
                    openSettings()
                } label: {
                    Text(
                        String(
                            localized: "vfox.ratelimit.open_settings",
                            defaultValue: "Proxy Settings",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func validatedHTTPURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host,
            !host.isEmpty
        else {
            return nil
        }
        return url
    }
}

// MARK: - Non-Proxy vfox Configuration Sheet

private struct VfoxConfigSettingsSheet: View {
    @Bindable var store: VfoxStore
    let viewMode: UIViewMode
    let onOpenAppSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    String(
                        localized: "vfox.config.title",
                        defaultValue: "vfox Non-Proxy Settings (vfox config)",
                        table: "CoreViews"
                    )
                )
                .font(.headline)

                Text(
                    String(
                        localized: "vfox.config.subtitle",
                        defaultValue:
                            "Applied via native vfox config CLI. Proxy configuration remains exclusively managed in Settings.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Form {
                if store.isLoadingVfoxConfig {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                String(
                                    localized: "vfox.config.loading",
                                    defaultValue: "Loading current vfox configuration…",
                                    table: "CoreViews"
                                )
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                if let loadError = store.vfoxConfigLoadError {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(
                                        String(
                                            localized: "vfox.config.load_failed_title",
                                            defaultValue: "Unable to Read Current vfox Configuration",
                                            table: "CoreViews"
                                        )
                                    )
                                    .font(.subheadline.weight(.semibold))

                                    Text(loadError)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Text(
                                        String(
                                            localized: "vfox.config.load_failed_note",
                                            defaultValue:
                                                "Saving is disabled until the current configuration loads so existing settings are not overwritten.",
                                            table: "CoreViews"
                                        )
                                    )
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }

                            Button {
                                Task { await store.loadVfoxConfig() }
                            } label: {
                                Text(
                                    String(
                                        localized: "vfox.action.retry",
                                        defaultValue: "Retry",
                                        table: "CoreViews"
                                    )
                                )
                                .frame(minHeight: 36)
                                .padding(.horizontal, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                            .disabled(store.isLoadingVfoxConfig)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(
                    String(
                        localized: "vfox.config.section.recommended",
                        defaultValue: "Recommended Settings",
                        table: "CoreViews"
                    )
                ) {
                    Toggle(
                        String(
                            localized: "vfox.config.legacy_file",
                            defaultValue: "Parse legacy version files (.nvmrc, .python-version)",
                            table: "CoreViews"
                        ),
                        isOn: $store.configLegacyVersionFileEnabled
                    )

                    Picker(
                        String(
                            localized: "vfox.config.legacy_strategy",
                            defaultValue: "Legacy file strategy",
                            table: "CoreViews"
                        ),
                        selection: $store.configLegacyVersionFileStrategy
                    ) {
                        Text("specified").tag("specified")
                        Text("latest_installed").tag("latest_installed")
                        Text("latest_available").tag("latest_available")
                    }
                }
                .disabled(!store.hasLoadedVfoxConfig || store.isLoadingVfoxConfig || store.isSavingVfoxConfig)

                if viewMode == .advanced {
                    Section(
                        String(
                            localized: "vfox.config.section.advanced",
                            defaultValue: "Advanced Settings",
                            table: "CoreViews"
                        )
                    ) {
                        Picker(
                            String(
                                localized: "vfox.config.path_mode",
                                defaultValue: "PATH activation mode (path.mode)",
                                table: "CoreViews"
                            ),
                            selection: $store.configPathMode
                        ) {
                            Text("baseline").tag("baseline")
                            Text("legacy").tag("legacy")
                            Text("aggressive").tag("aggressive")
                        }

                        TextField(
                            String(
                                localized: "vfox.config.sdk_path",
                                defaultValue: "Custom SDK storage path (storage.sdkPath)",
                                table: "CoreViews"
                            ),
                            text: $store.configSDKPath
                        )
                    }
                    .disabled(!store.hasLoadedVfoxConfig || store.isLoadingVfoxConfig || store.isSavingVfoxConfig)
                } else {
                    Section {
                        HStack {
                            Text(
                                String(
                                    localized: "vfox.config.advanced_hidden",
                                    defaultValue:
                                        "Switch to Advanced mode in Settings to configure path.mode and storage.sdkPath.",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer()
                            Button(action: onOpenAppSettings) {
                                Text(
                                    String(
                                        localized: "vfox.config.open_settings",
                                        defaultValue: "Open Settings",
                                        table: "CoreViews"
                                    )
                                )
                                .frame(minHeight: 36)
                                .padding(.horizontal, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if let status = store.vfoxConfigStatusMessage {
                    Section {
                        Label(status, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button {
                    dismiss()
                } label: {
                    Text(String(localized: "vfox.config.close", defaultValue: "Close", table: "CoreViews"))
                        .frame(minWidth: 72, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    Task { await store.saveVfoxConfig(includeAdvanced: viewMode == .advanced) }
                } label: {
                    Text(String(localized: "vfox.config.save", defaultValue: "Save vfox Config", table: "CoreViews"))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.hasLoadedVfoxConfig || store.isLoadingVfoxConfig || store.isSavingVfoxConfig)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 420)
    }
}

// MARK: - Custom --source Plugin Sheet (Advanced Mode)

private struct VfoxCustomPluginSheet: View {
    @Bindable var store: VfoxStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(
                String(
                    localized: "vfox.custom.title",
                    defaultValue: "Add Custom --source vfox Plugin",
                    table: "CoreViews"
                )
            )
            .font(.headline)

            Text(
                String(
                    localized: "vfox.custom.warning",
                    defaultValue:
                        "Third-party --source plugins disable background version auto-refresh for security. Only add URLs you trust.",
                    table: "CoreViews"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            TextField(
                String(
                    localized: "vfox.custom.alias_placeholder",
                    defaultValue: "Plugin alias (e.g. my-sdk)",
                    table: "CoreViews"
                ),
                text: $store.customPluginAlias
            )
            .textFieldStyle(.roundedBorder)

            TextField(
                String(
                    localized: "vfox.custom.url_placeholder",
                    defaultValue: "https://example.com/plugin.zip",
                    table: "CoreViews"
                ),
                text: $store.customPluginSourceURLText
            )
            .textFieldStyle(.roundedBorder)

            HStack {
                Button {
                    dismiss()
                } label: {
                    Text(String(localized: "vfox.custom.cancel", defaultValue: "Cancel", table: "CoreViews"))
                        .frame(minWidth: 72, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    let alias = store.customPluginAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                    let urlText = store.customPluginSourceURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !alias.isEmpty,
                        let url = URL(string: urlText),
                        url.scheme?.lowercased() == "https",
                        let host = url.host,
                        !host.isEmpty
                    else {
                        return
                    }
                    dismiss()
                    Task {
                        await store.addPlugin(name: alias, sourceURL: url, alias: alias)
                    }
                } label: {
                    Text(String(localized: "vfox.custom.add", defaultValue: "Add Plugin", table: "CoreViews"))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    store.customPluginAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || {
                            let url = URL(
                                string: store.customPluginSourceURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            return url?.scheme?.lowercased() != "https" || (url?.host ?? "").isEmpty
                        }()
                )
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - Control Chrome Modifier

private struct VfoxChromeSurfaceStyle: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        } else {
            content
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

#Preview {
    VfoxCenterView()
        .environment(AppState.preview())
        .frame(width: 960, height: 700)
}

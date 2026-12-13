import AppKit
import RackCore
import SwiftUI

struct QuickLaunchView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var store = QuickLaunchStore()
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerChrome
            Divider()
            filterBar
            Divider()

            if store.hasPendingShellSync {
                pendingShellSyncBanner
            }
            if let errorMessage = store.errorBannerMessage {
                errorBanner(message: errorMessage)
            }
            if let statusMessage = store.statusBannerMessage {
                statusBanner(message: statusMessage)
            }

            contentBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await store.bind(to: appState)
        }
        .onDisappear {
            store.stopListening()
        }
        .onChange(of: appState.searchFocusTrigger) { _, _ in
            guard appState.selectedSection == .quickLaunch else { return }
            isSearchFocused = true
        }
        .onChange(of: appState.refreshTrigger) { _, _ in
            guard appState.selectedSection == .quickLaunch else { return }
            Task {
                await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            }
        }
        .onChange(of: appState.foregroundRefreshToken) { _, _ in
            store.refreshShortcutHint()
            Task {
                await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            }
        }
        .sheet(isPresented: $store.isEditorSheetPresented) {
            QuickLaunchAliasEditorSheet(store: store)
        }
        .confirmationDialog(
            String(
                localized: "quicklaunch.delete.confirm_title",
                defaultValue: "Remove Short Alias?",
                table: "AuxViews"
            ),
            isPresented: Binding(
                get: { store.aliasPendingDeletion != nil },
                set: { presented in
                    if !presented {
                        store.aliasPendingDeletion = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button(
                String(localized: "quicklaunch.delete.action", defaultValue: "Delete Alias", table: "AuxViews"),
                role: .destructive
            ) {
                Task { await store.confirmDeletePendingAlias() }
            }
            Button(
                String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"),
                role: .cancel
            ) {
                store.aliasPendingDeletion = nil
            }
        } message: {
            if let alias = store.aliasPendingDeletion {
                Text(
                    String(
                        localized: "quicklaunch.delete.confirm_message",
                        defaultValue:
                            "Removing '\(alias.alias)' deletes it from the Quick Launcher and removes its Zsh function from shell.zsh. The target application will not be uninstalled.",
                        table: "AuxViews"
                    )
                )
            }
        }
    }

    // MARK: - Header Control Chrome (Liquid Glass on Chrome Only)

    private var headerChrome: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "quicklaunch.header.title",
                            defaultValue: "Quick Launch & Short Aliases",
                            table: "AuxViews"
                        )
                    )
                    .font(.title2.weight(.semibold))

                    Text(
                        String(
                            localized: "quicklaunch.header.subtitle",
                            defaultValue:
                                "Floating app launcher with collision-safe Zsh functions synced automatically for Cask apps and manual shortcuts.",
                            table: "AuxViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        shortcutHintButton

                        Button {
                            appState.toggleQuickLauncher()
                        } label: {
                            Label(
                                String(
                                    localized: "quicklaunch.action.test_launcher",
                                    defaultValue: "Test Floating Quick Launcher",
                                    table: "AuxViews"
                                ),
                                systemImage: "bolt.circle.fill"
                            )
                            .frame(minHeight: 36)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("cmdrack.quicklaunch.testLauncher")

                        Button {
                            store.openAddSheet()
                        } label: {
                            Label(
                                String(
                                    localized: "quicklaunch.action.add_alias",
                                    defaultValue: "Add Alias",
                                    table: "AuxViews"
                                ),
                                systemImage: "plus"
                            )
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(QuickLaunchChromePill(reduceTransparency: reduceTransparency))
                        .accessibilityIdentifier("cmdrack.quicklaunch.add")
                    }
                }
            }

            HStack(spacing: 12) {
                summaryChip(
                    title: String(
                        localized: "quicklaunch.metric.total", defaultValue: "Total Aliases", table: "AuxViews"),
                    value: "\(store.aliases.count)",
                    systemImage: "bolt.circle"
                )
                summaryChip(
                    title: String(
                        localized: "quicklaunch.metric.auto_cask",
                        defaultValue: "Auto Cask",
                        table: "AuxViews"
                    ),
                    value: "\(store.autoCaskCount)",
                    systemImage: "shippingbox"
                )
                summaryChip(
                    title: String(localized: "quicklaunch.metric.manual", defaultValue: "Manual", table: "AuxViews"),
                    value: "\(store.manualCount)",
                    systemImage: "hand.tap"
                )
                summaryChip(
                    title: String(
                        localized: "quicklaunch.metric.zsh_synced",
                        defaultValue: "Synced to Zsh",
                        table: "AuxViews"
                    ),
                    value: "\(store.syncedToTerminalCount)",
                    systemImage: "terminal"
                )
                Spacer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var shortcutHintButton: some View {
        Button {
            openSettings()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isQuickLaunchEnabled ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(
                    String(
                        localized: "quicklaunch.hotkey.label",
                        defaultValue: "Hotkey: \(store.shortcutHint)",
                        table: "AuxViews"
                    )
                )
                .font(.caption.monospaced().weight(.semibold))
            }
            .frame(minHeight: 36)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(QuickLaunchChromePill(reduceTransparency: reduceTransparency))
        .help(
            String(
                localized: "quicklaunch.hotkey.help",
                defaultValue: "Open Settings to customize or disable the global Quick Launcher shortcut",
                table: "AuxViews"
            )
        )
    }

    private func summaryChip(title: String, value: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.45), in: Capsule())
    }

    // MARK: - Search & Filter Bar

    private var filterBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(
                    String(
                        localized: "quicklaunch.search.placeholder",
                        defaultValue: "Filter aliases, apps, or Cask tokens (⌘F)…",
                        table: "AuxViews"
                    ),
                    text: $store.searchQuery
                )
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .accessibilityIdentifier("cmdrack.quicklaunch.search")

                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        String(
                            localized: "quicklaunch.search.clear",
                            defaultValue: "Clear search filter",
                            table: "AuxViews"
                        )
                    )
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.75)
            }

            Picker(
                String(localized: "quicklaunch.filter.label", defaultValue: "Origin", table: "AuxViews"),
                selection: $store.originFilter
            ) {
                ForEach(QuickLaunchOriginFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            Button {
                Task { await store.pruneOrphanedAutoAliases() }
            } label: {
                Label(
                    String(
                        localized: "quicklaunch.action.prune_orphans",
                        defaultValue: "Prune Stale",
                        table: "AuxViews"
                    ),
                    systemImage: "sparkles"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(store.isSaving || store.autoCaskCount == 0)
            .help(
                String(
                    localized: "quicklaunch.action.prune_orphans_help",
                    defaultValue: "Remove auto-Cask aliases whose target .app or Caskroom folder no longer exists",
                    table: "AuxViews"
                )
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: - Banners

    private var pendingShellSyncBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(
                String(
                    localized: "quicklaunch.banner.pending_shell_sync",
                    defaultValue:
                        "Aliases were saved, but syncing Zsh functions to ~/.config/cmdrack/shell.zsh is pending.",
                    table: "AuxViews"
                )
            )
            .font(.callout)
            .lineLimit(2)
            Spacer()
            Button {
                Task { await store.retryPendingShellSync() }
            } label: {
                Text(
                    String(
                        localized: "quicklaunch.action.retry_shell_sync",
                        defaultValue: "Retry Sync",
                        table: "AuxViews"
                    )
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(store.isSaving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button {
                Task {
                    await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
                }
            } label: {
                Text(String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.red.opacity(0.1))
    }

    private func statusBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button {
                store.dismissStatusBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(.green.opacity(0.1))
    }

    // MARK: - Main Content (Dense List — Strictly No Liquid Glass)

    @ViewBuilder
    private var contentBody: some View {
        if store.isLoading && store.aliases.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(
                    String(
                        localized: "quicklaunch.loading",
                        defaultValue: "Loading short-alias registry and scanning applications…",
                        table: "AuxViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.filteredAliases.isEmpty {
            emptyStateView
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(store.filteredAliases) { entry in
                        QuickLaunchAliasRow(
                            entry: entry,
                            icon: store.icon(for: entry.targetPath),
                            appExists: store.targetAppExists(at: entry.targetPath),
                            isBusy: store.isSaving,
                            onToggleEnabled: { enabled in
                                Task { await store.setAliasEnabled(entry, enabled: enabled) }
                            },
                            onToggleSyncZsh: { sync in
                                Task { await store.setSyncTerminalFunction(entry, sync: sync) }
                            },
                            onLaunch: {
                                store.launchApplication(at: entry.targetPath)
                            },
                            onEdit: {
                                store.openEditSheet(for: entry)
                            },
                            onReveal: {
                                store.revealInFinder(path: entry.targetPath)
                            },
                            onDelete: {
                                store.aliasPendingDeletion = entry
                            }
                        )
                    }
                }
                .padding(20)
            }
        }
    }

    private var emptyStateView: some View {
        let hasActiveFilter = !store.searchQuery.isEmpty || store.originFilter != .all
        return ContentUnavailableView {
            Label(
                hasActiveFilter
                    ? String(
                        localized: "quicklaunch.empty.filtered_title",
                        defaultValue: "No Matching Short Aliases",
                        table: "AuxViews"
                    )
                    : String(
                        localized: "quicklaunch.empty.title",
                        defaultValue: "No Short Aliases Yet",
                        table: "AuxViews"
                    ),
                systemImage: "bolt.slash"
            )
        } description: {
            Text(
                hasActiveFilter
                    ? String(
                        localized: "quicklaunch.empty.filtered_desc",
                        defaultValue: "Try clearing the search query or switching the origin filter.",
                        table: "AuxViews"
                    )
                    : String(
                        localized: "quicklaunch.empty.desc",
                        defaultValue:
                            "Cask apps installed via CmdRack automatically register short aliases here, or you can manually bind any installed .app.",
                        table: "AuxViews"
                    )
            )
        } actions: {
            if hasActiveFilter {
                Button {
                    store.searchQuery = ""
                    store.originFilter = .all
                } label: {
                    Text(
                        String(
                            localized: "quicklaunch.empty.clear_filters",
                            defaultValue: "Clear Filters",
                            table: "AuxViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    store.openAddSheet()
                } label: {
                    Label(
                        String(
                            localized: "quicklaunch.empty.add_first",
                            defaultValue: "Add Manual Alias",
                            table: "AuxViews"
                        ),
                        systemImage: "plus"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Alias Registry Row

private struct QuickLaunchAliasRow: View {
    let entry: LaunchAlias
    let icon: NSImage
    let appExists: Bool
    let isBusy: Bool
    let onToggleEnabled: (Bool) -> Void
    let onToggleSyncZsh: (Bool) -> Void
    let onLaunch: () -> Void
    let onEdit: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
                .opacity(entry.enabled ? 1.0 : 0.45)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.alias)
                        .font(.body.monospaced().weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(
                            entry.enabled ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(entry.enabled ? Color.accentColor : .secondary)

                    Text(QuickLaunchStore.displayName(forTargetPath: entry.targetPath))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)

                    originBadge

                    if !appExists {
                        Label(
                            String(
                                localized: "quicklaunch.row.missing_app",
                                defaultValue: "App Missing",
                                table: "AuxViews"
                            ),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.orange.opacity(0.14), in: Capsule())
                    }
                }

                Text(entry.targetPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 10)

            HStack(spacing: 12) {
                Toggle(
                    String(localized: "quicklaunch.row.enabled", defaultValue: "Enabled", table: "AuxViews"),
                    isOn: Binding(
                        get: { entry.enabled },
                        set: { onToggleEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isBusy)

                Toggle(
                    String(localized: "quicklaunch.row.zsh_func", defaultValue: "Zsh Function", table: "AuxViews"),
                    isOn: Binding(
                        get: { entry.syncTerminalFunc },
                        set: { onToggleSyncZsh($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isBusy || !entry.enabled)

                HStack(spacing: 4) {
                    Button(action: onLaunch) {
                        Image(systemName: "play.fill")
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(!appExists)
                    .help(
                        String(
                            localized: "quicklaunch.row.launch_help",
                            defaultValue: "Launch Application",
                            table: "AuxViews"
                        )
                    )
                    .accessibilityLabel(
                        String(
                            localized: "quicklaunch.row.launch_help",
                            defaultValue: "Launch Application",
                            table: "AuxViews"
                        )
                    )

                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .help(
                        String(
                            localized: "quicklaunch.row.edit_help",
                            defaultValue: "Edit Alias",
                            table: "AuxViews"
                        )
                    )
                    .accessibilityLabel(
                        String(
                            localized: "quicklaunch.row.edit_help",
                            defaultValue: "Edit Alias",
                            table: "AuxViews"
                        )
                    )

                    Button(action: onReveal) {
                        Image(systemName: "folder")
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(!appExists)
                    .help(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        )
                    )
                    .accessibilityLabel(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        )
                    )

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .help(
                        String(
                            localized: "quicklaunch.row.delete_help",
                            defaultValue: "Delete Alias",
                            table: "AuxViews"
                        )
                    )
                    .accessibilityLabel(
                        String(
                            localized: "quicklaunch.row.delete_help",
                            defaultValue: "Delete Alias",
                            table: "AuxViews"
                        )
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var originBadge: some View {
        let label: String =
            if entry.origin == .autoCask, let token = entry.caskToken, !token.isEmpty {
                String(
                    localized: "quicklaunch.origin.auto_cask_token",
                    defaultValue: "Cask: \(token)",
                    table: "AuxViews"
                )
            } else if entry.origin == .autoCask {
                String(localized: "quicklaunch.filter.auto_cask", defaultValue: "Auto Cask", table: "AuxViews")
            } else {
                String(localized: "quicklaunch.filter.manual", defaultValue: "Manual", table: "AuxViews")
            }

        return Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.65), in: Capsule())
    }
}

// MARK: - Add / Edit Short Alias Sheet

private struct QuickLaunchAliasEditorSheet: View {
    @Bindable var store: QuickLaunchStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: store.editingAlias == nil ? "plus.circle.fill" : "pencil.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        store.editingAlias == nil
                            ? String(
                                localized: "quicklaunch.editor.add_title",
                                defaultValue: "Add Manual Short Alias",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "quicklaunch.editor.edit_title",
                                defaultValue: "Edit Short Alias",
                                table: "AuxViews"
                            )
                    )
                    .font(.headline)

                    Text(
                        String(
                            localized: "quicklaunch.editor.subtitle",
                            defaultValue:
                                "Short aliases appear first in the floating Quick Launcher and optionally sync as collision-safe Zsh functions.",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Divider()

            if store.editingAlias == nil {
                targetApplicationPickerSection
            } else {
                selectedTargetSummaryCard
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(
                    String(
                        localized: "quicklaunch.editor.alias_label",
                        defaultValue: "Short Alias",
                        table: "AuxViews"
                    )
                )
                .font(.subheadline.weight(.semibold))

                TextField(
                    String(
                        localized: "quicklaunch.editor.alias_placeholder",
                        defaultValue: "e.g. cot, gh, dg",
                        table: "AuxViews"
                    ),
                    text: $store.draftAliasText
                )
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .accessibilityIdentifier("cmdrack.quicklaunch.aliasField")

                if let errorText = store.validationFeedbackMessage {
                    Label(errorText, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if store.isAliasValidated && !store.normalizedDraftAlias.isEmpty {
                    Label(
                        String(
                            localized: "quicklaunch.validation.available",
                            defaultValue:
                                "Available — no conflict with POSIX/CLI commands or existing aliases.",
                            table: "AuxViews"
                        ),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.green)
                } else {
                    Text(
                        String(
                            localized: "quicklaunch.editor.alias_hint",
                            defaultValue:
                                "2–16 lowercase letters, digits, '-' or '_'. Reserved POSIX/CLI names (ls, cd, git, brew, vfox…) are blocked.",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Toggle(
                String(
                    localized: "quicklaunch.editor.sync_zsh_toggle",
                    defaultValue: "Sync collision-safe Zsh function to ~/.config/cmdrack/shell.zsh",
                    table: "AuxViews"
                ),
                isOn: $store.draftSyncTerminalFunc
            )

            if let preview = store.generatedTerminalFunctionPreview {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "quicklaunch.editor.zsh_preview",
                            defaultValue: "Generated Zsh Function Guard",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                    Text(preview)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    store.dismissEditorSheet()
                } label: {
                    Text(String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"))
                        .frame(minWidth: 78, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    Task { await store.saveDraftAlias() }
                } label: {
                    Text(
                        store.editingAlias == nil
                            ? String(
                                localized: "quicklaunch.editor.create_action",
                                defaultValue: "Create Alias",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "quicklaunch.editor.save_action",
                                defaultValue: "Save Changes",
                                table: "AuxViews"
                            )
                    )
                    .frame(minWidth: 110, minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!store.canSaveDraft)
                .accessibilityIdentifier("cmdrack.quicklaunch.saveAlias")
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private var targetApplicationPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(
                    String(
                        localized: "quicklaunch.editor.target_app",
                        defaultValue: "Target Application (.app)",
                        table: "AuxViews"
                    )
                )
                .font(.subheadline.weight(.semibold))

                Spacer()

                Button {
                    store.chooseApplicationWithOpenPanel()
                } label: {
                    Label(
                        String(
                            localized: "quicklaunch.editor.browse_app",
                            defaultValue: "Choose .app…",
                            table: "AuxViews"
                        ),
                        systemImage: "folder.badge.plus"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.quicklaunch.browseApp")
            }

            if store.isTargetPathValid {
                selectedTargetSummaryCard
            }

            TextField(
                String(
                    localized: "quicklaunch.editor.search_apps",
                    defaultValue: "Search discovered applications…",
                    table: "AuxViews"
                ),
                text: $store.appPickerSearchQuery
            )
            .textFieldStyle(.roundedBorder)

            ScrollView {
                LazyVStack(spacing: 4) {
                    if store.filteredDiscoveredApps.isEmpty {
                        Text(
                            String(
                                localized: "quicklaunch.editor.no_discovered_apps",
                                defaultValue: "No matching discovered apps. Use 'Choose .app…' to pick any bundle.",
                                table: "AuxViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                    } else {
                        ForEach(store.filteredDiscoveredApps) { app in
                            let isSelected = store.draftTargetPath == app.path
                            Button {
                                store.selectDiscoveredApp(app)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(nsImage: store.icon(for: app.path))
                                        .resizable()
                                        .frame(width: 24, height: 24)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(app.name)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(app.path)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }

                                    Spacer()

                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(6)
            }
            .frame(height: 150)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.75)
            }
        }
    }

    private var selectedTargetSummaryCard: some View {
        HStack(spacing: 10) {
            Image(nsImage: store.icon(for: store.draftTargetPath))
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(store.draftTargetDisplayName)
                    .font(.callout.weight(.semibold))
                Text(store.draftTargetPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Chrome Pill Style (Liquid Glass + Reduce Transparency Fallback)

private struct QuickLaunchChromePill: ViewModifier {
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
    QuickLaunchView()
        .environment(AppState.preview())
        .frame(width: 940, height: 680)
}

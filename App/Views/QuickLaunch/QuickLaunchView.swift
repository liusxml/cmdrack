import AppKit
import RackCore
import SwiftUI

/// Composition root for `Quick Launch` short-alias management.
///
/// Header actions (`Add Alias` and low-priority `Hotkey`) live in `MainShellView`'s single-layer
/// Window Toolbar, while native `.searchable(placement: .toolbar)` promotes the filter field
/// without duplicating chrome or triggering main-thread disk I/O.
struct QuickLaunchView: View {
    @Environment(AppShellState.self) private var appState

    @Bindable var store: QuickLaunchStore
    @FocusState private var isSearchFocused: Bool
    @State private var isLegacyDeleteDialogPresented = false

    var body: some View {
        VStack(spacing: 0) {
            scopeBar
            Divider()

            statusBanners

            contentBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .searchable(
            text: $store.searchQuery,
            placement: .toolbar,
            prompt: Text(
                String(
                    localized: "quicklaunch.search.placeholder",
                    defaultValue: "Filter aliases, apps, or Cask tokens (⌘F)…",
                    table: "AuxViews"
                )
            )
        )
        .searchFocused($isSearchFocused)
        .searchPresentationToolbarBehavior(.avoidHidingContent)
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .quickLaunch,
            onRefresh: {
                await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            },
            onSearchFocus: { isSearchFocused = true },
            onForegroundRefresh: {
                store.refreshShortcutHint()
                await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
            }
        )
        .sheet(isPresented: $store.isEditorSheetPresented) {
            QuickLaunchAliasEditorSheet(store: store)
        }
        .modifier(
            QuickLaunchDeleteConfirmationModifier(
                aliasPendingDeletion: $store.aliasPendingDeletion,
                isLegacyDialogPresented: $isLegacyDeleteDialogPresented,
                onConfirmDelete: { alias in
                    Task { await store.deleteAlias(alias) }
                }
            )
        )
    }

    // MARK: - Single-Row Scope Bar

    private var scopeBar: some View {
        RackScopeBar(
            items: QuickLaunchOriginFilter.allCases,
            selection: $store.originFilter,
            title: { $0.title },
            count: { filter in
                switch filter {
                case .all:
                    store.aliases.count
                case .autoCask:
                    store.autoCaskCount
                case .manual:
                    store.manualCount
                }
            },
            trailing: {
                if store.autoCaskCount > 0 {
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
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isSaving)
                    .help(
                        String(
                            localized: "quicklaunch.action.prune_orphans_help",
                            defaultValue:
                                "Remove auto-Cask aliases whose target .app or Caskroom folder no longer exists",
                            table: "AuxViews"
                        )
                    )
                }
            }
        )
    }

    // MARK: - Inline Banners

    @ViewBuilder
    private var statusBanners: some View {
        if store.hasPendingShellSync {
            RackInlineBanner(
                severity: .warning,
                style: .topStrip,
                message: String(
                    localized: "quicklaunch.banner.pending_shell_sync",
                    defaultValue:
                        "Aliases were saved, but syncing Zsh functions to ~/.config/cmdrack/shell.zsh is pending.",
                    table: "AuxViews"
                ),
                actionTitle: String(
                    localized: "quicklaunch.action.retry_shell_sync",
                    defaultValue: "Retry Sync",
                    table: "AuxViews"
                ),
                isActionDisabled: store.isSaving,
                onAction: {
                    Task { await store.retryPendingShellSync() }
                }
            )
        }

        if let errorMessage = store.errorBannerMessage {
            RackInlineBanner(
                severity: .error,
                style: .topStrip,
                message: errorMessage,
                actionTitle: String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"),
                onAction: {
                    Task {
                        await store.refresh(rescanApplications: !(appState.isPreviewMode || appState.isUITestMode))
                    }
                }
            )
        }

        if let statusMessage = store.statusBannerMessage {
            RackInlineBanner(
                severity: .success,
                style: .topStrip,
                message: statusMessage,
                onDismiss: {
                    store.dismissStatusBanner()
                }
            )
        }
    }

    // MARK: - Native List Body (Zero Liquid Glass, Zero Main-Thread Disk I/O)

    @ViewBuilder
    private var contentBody: some View {
        if store.isLoading && store.aliases.isEmpty {
            RackLoadingStateView(
                String(
                    localized: "quicklaunch.loading",
                    defaultValue: "Loading short-alias registry and scanning applications…",
                    table: "AuxViews"
                )
            )
        } else if store.filteredAliases.isEmpty {
            emptyStateView
        } else {
            List(store.filteredAliases, selection: $store.selectedAliasID) { entry in
                QuickLaunchAliasRow(
                    entry: entry,
                    icon: store.icon(for: entry.targetPath),
                    appExists: store.targetAppExists(at: entry.targetPath),
                    isSelected: store.selectedAliasID == entry.id,
                    isBusy: store.isSaving,
                    onToggleEnabled: { enabled in
                        await store.setAliasEnabled(entry, enabled: enabled)
                    },
                    onToggleSyncZsh: { sync in
                        await store.setSyncTerminalFunction(entry, sync: sync)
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
                    onCopyAlias: {
                        store.copyAlias(entry.alias)
                    },
                    onDelete: {
                        store.aliasPendingDeletion = entry
                    }
                )
                .tag(entry.id)
                .listRowInsets(
                    EdgeInsets(
                        top: RackSpacing.xs, leading: RackSpacing.md, bottom: RackSpacing.xs, trailing: RackSpacing.md))
            }
            .listStyle(.inset(alternatesRowBackgrounds: false))
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    private var emptyStateView: some View {
        let hasActiveFilter = !store.searchQuery.isEmpty || store.originFilter != .all
        return RackEmptyStateView(
            title: hasActiveFilter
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
            systemImage: "bolt.slash",
            description: hasActiveFilter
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
                ),
            actionTitle: hasActiveFilter
                ? String(
                    localized: "quicklaunch.empty.clear_filters",
                    defaultValue: "Clear Filters",
                    table: "AuxViews"
                )
                : String(
                    localized: "quicklaunch.empty.add_first",
                    defaultValue: "Add Manual Alias",
                    table: "AuxViews"
                ),
            actionSystemImage: hasActiveFilter ? nil : "plus"
        ) {
            if hasActiveFilter {
                store.searchQuery = ""
                store.originFilter = .all
            } else {
                store.openAddSheet()
            }
        }
    }
}

// MARK: - Progressive macOS 27 Item-Bound Confirmation Dialog

private struct QuickLaunchDeleteConfirmationModifier: ViewModifier {
    @Binding var aliasPendingDeletion: LaunchAlias?
    @Binding var isLegacyDialogPresented: Bool
    let onConfirmDelete: (LaunchAlias) -> Void

    private var dialogTitle: String {
        String(
            localized: "quicklaunch.delete.confirm_title",
            defaultValue: "Remove Short Alias?",
            table: "AuxViews"
        )
    }

    func body(content: Content) -> some View {
        if #available(macOS 27, *) {
            content.confirmationDialog(
                dialogTitle,
                item: $aliasPendingDeletion,
                titleVisibility: .visible
            ) { alias in
                dialogActions(for: alias)
            } message: { alias in
                dialogMessage(for: alias)
            }
        } else {
            content
                .onChange(of: aliasPendingDeletion) { _, newValue in
                    isLegacyDialogPresented = (newValue != nil)
                }
                .onChange(of: isLegacyDialogPresented) { _, presented in
                    if !presented {
                        aliasPendingDeletion = nil
                    }
                }
                .confirmationDialog(
                    dialogTitle,
                    isPresented: $isLegacyDialogPresented,
                    titleVisibility: .visible,
                    presenting: aliasPendingDeletion
                ) { alias in
                    dialogActions(for: alias)
                } message: { alias in
                    dialogMessage(for: alias)
                }
        }
    }

    @ViewBuilder
    private func dialogActions(for alias: LaunchAlias) -> some View {
        Button(
            String(localized: "quicklaunch.delete.action", defaultValue: "Delete Alias", table: "AuxViews"),
            role: .destructive
        ) {
            onConfirmDelete(alias)
        }

        Button(
            String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"),
            role: .cancel
        ) {
            aliasPendingDeletion = nil
        }
    }

    private func dialogMessage(for alias: LaunchAlias) -> some View {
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

#Preview("Quick Launch — Light (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .quickLaunch
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("Quick Launch — Dark (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .quickLaunch
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("Quick Launch — Narrow (920×620)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .quickLaunch
    return MainShellView()
        .environment(previewState)
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}

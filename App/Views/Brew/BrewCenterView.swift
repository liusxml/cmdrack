import RackCore
import SwiftUI

/// Composition root for `Apps · brew`.
///
/// Hosts a compact `BrewScopeBar`, conditional `BrewGuardrailCard`, native `List(selection:)`
/// package catalog, and a collapsible `.inspector(isPresented:)` mounted above `TerminalDrawerView`
/// so the terminal keeps full detail width even on `920×620` windows.
struct BrewCenterView: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.openSettings) private var openSettings

    @Bindable var store: BrewStore
    @State private var isGuardrailEscapeExpanded = false
    @State private var expiredRateLimitDate: Date?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            BrewScopeBar(store: store, isAppWriteTaskActive: appState.hasActiveWriteTask)

            if let syncMessage = store.syncStatusMessage {
                RackInlineBanner(
                    severity: .info,
                    style: .topStrip,
                    message: syncMessage,
                    onDismiss: { store.dismissSyncStatusMessage() }
                )
            }

            if let resetDate = store.rateLimitResetDate {
                if expiredRateLimitDate != resetDate && resetDate > Date() {
                    TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
                        let remaining = max(0, Int(ceil(resetDate.timeIntervalSince(timeline.date))))
                        rateLimitBanner(remaining: remaining)
                    }
                    .task(id: resetDate) {
                        let delay = resetDate.timeIntervalSinceNow
                        if delay > 0 {
                            try? await Task.sleep(for: .seconds(delay))
                        }
                        if !Task.isCancelled {
                            expiredRateLimitDate = resetDate
                        }
                    }
                } else {
                    rateLimitBanner(remaining: 0)
                }
            } else if let errorMessage = store.recoverableErrorMessage {
                RackInlineBanner(
                    severity: .warning,
                    style: .topStrip,
                    message: errorMessage,
                    actionTitle: String(localized: "brew.action.retry", defaultValue: "Retry", table: "CoreViews"),
                    onAction: { store.executeSearchImmediately() }
                )
            }

            if let guardrail = store.activeGuardrailClassification, guardrail.shouldRedirectToVfox {
                BrewGuardrailCard(
                    classification: guardrail,
                    isEscapeExpanded: $isGuardrailEscapeExpanded,
                    isBusy: store.isPlanningMutation || store.isExecutingMutation || appState.hasActiveWriteTask,
                    onJumpToVfox: { plugin in
                        appState.navigate(to: .vfox(selectPlugin: plugin))
                    },
                    onBypassInstall: {
                        Task {
                            await store.preparePlan(
                                action: .install,
                                kind: .formula,
                                target: guardrail.formulaToken,
                                bypassRuntimeGuardrail: true
                            )
                        }
                    }
                )
                .padding(.horizontal, RackSpacing.md)
                .padding(.vertical, RackSpacing.sm)
                Divider()
            } else {
                Divider()
            }

            resultsContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .inspector(isPresented: $store.isInspectorPresented) {
            BrewPackageInspector(
                store: store,
                isAppWriteTaskActive: appState.hasActiveWriteTask
            )
            .inspectorColumnWidth(min: 300, ideal: 350, max: 420)
        }
        .searchable(
            text: $store.searchQuery,
            placement: .toolbar,
            prompt: Text(
                String(
                    localized: "brew.search.placeholder",
                    defaultValue: "Search Homebrew Formulae & Casks (⌘F)…",
                    table: "CoreViews"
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
            section: .brew,
            onRefresh: { await store.refreshAll() },
            onSearchFocus: { isSearchFocused = true },
            onForegroundRefresh: { await store.refreshAll() }
        )
        .onChange(of: store.activeGuardrailClassification) { _, _ in
            isGuardrailEscapeExpanded = false
        }
        .sheet(item: $store.presentedPlan) { presented in
            BrewMutationPreviewSheet(
                presentedPlan: presented,
                sanitizedDryRunOutput: store.sanitizedPresentedPlanDryRunOutput,
                isExecuting: store.isExecutingMutation || appState.hasActiveWriteTask,
                onSwitchToVfox: { plugin in
                    store.presentedPlan = nil
                    appState.navigate(to: .vfox(selectPlugin: plugin))
                },
                onBypassGuardrail: {
                    let plan = presented.plan
                    let presentationID = presented.id
                    Task {
                        await store.preparePlan(
                            action: plan.action,
                            kind: plan.kind,
                            target: plan.target,
                            bypassRuntimeGuardrail: true,
                            expectedPresentationID: presentationID
                        )
                    }
                },
                onConfirm: {
                    store.executePresentedPlan()
                },
                onCancel: {
                    store.presentedPlan = nil
                }
            )
        }
        .sheet(isPresented: $store.isEnvSettingsPresented) {
            BrewEnvSettingsSheet(
                store: store,
                viewMode: appState.viewMode,
                onOpenAppSettings: {
                    store.isEnvSettingsPresented = false
                    openSettings()
                }
            )
        }
        .sheet(isPresented: $store.isMaintenanceSheetPresented) {
            BrewMaintenanceSheet(
                store: store,
                isAppWriteTaskActive: appState.hasActiveWriteTask
            )
        }
        .sheet(isPresented: $store.isServicesSheetPresented) {
            BrewServicesSheet(
                appState: appState,
                isAppWriteTaskActive: appState.hasActiveWriteTask,
                onDismiss: { store.isServicesSheetPresented = false }
            )
        }
        .sheet(isPresented: $store.isTapTrustSheetPresented) {
            BrewTapTrustSheet(
                appState: appState,
                isAppWriteTaskActive: appState.hasActiveWriteTask,
                onDismiss: { store.isTapTrustSheetPresented = false }
            )
        }
        .sheet(isPresented: $store.isBundleSheetPresented) {
            BrewBundleSheet(
                appState: appState,
                isAppWriteTaskActive: appState.hasActiveWriteTask,
                onDismiss: { store.isBundleSheetPresented = false }
            )
        }
    }

    // MARK: - Rate Limit Banner Helper

    private func rateLimitBanner(remaining: Int) -> some View {
        RackInlineBanner(
            severity: .warning,
            style: .topStrip,
            message: remaining > 0
                ? String(
                    localized: "brew.swr.rate_limited",
                    defaultValue: "Rate limited — showing cached results. Retry available shortly.",
                    table: "BrewOps"
                ) + " (\(remaining)s)"
                : String(
                    localized: "brew.swr.ready_to_retry",
                    defaultValue: "Cached results active — ready to retry catalog sync.",
                    table: "BrewOps"
                ),
            actionTitle: String(localized: "brew.action.retry", defaultValue: "Retry", table: "CoreViews"),
            isActionDisabled: remaining > 0 || store.isSyncingCatalog,
            onAction: { Task { await store.syncCatalog(force: true) } }
        )
    }

    // MARK: - Results List / Empty / Loading States

    @ViewBuilder
    private var resultsContent: some View {
        let isBusy = store.isPlanningMutation || store.isExecutingMutation || appState.hasActiveWriteTask

        if store.isSearching && store.results.isEmpty {
            RackLoadingStateView(
                String(
                    localized: "brew.search.loading",
                    defaultValue: "Searching local Homebrew FTS5 index…",
                    table: "CoreViews"
                )
            )
        } else if store.results.isEmpty {
            emptyResultsState
        } else {
            List(selection: $store.selectedResultID) {
                ForEach(store.rowSnapshots) { snapshot in
                    BrewPackageRow(
                        snapshot: snapshot,
                        isBusy: isBusy,
                        isPinning: store.isPinningPackage,
                        onPlanMutation: { action in
                            Task {
                                await store.preparePlan(
                                    action: action,
                                    kind: snapshot.kind,
                                    target: snapshot.token,
                                    bypassRuntimeGuardrail: false
                                )
                            }
                        },
                        onTogglePin: {
                            Task {
                                await store.togglePin(
                                    kind: snapshot.kind,
                                    target: snapshot.token,
                                    currentlyPinned: snapshot.pinned
                                )
                            }
                        },
                        onCopyPrimaryCLI: {
                            if let item = store.resultsByID[snapshot.id] {
                                store.copyPrimaryCLICommand(for: item)
                            }
                        },
                        onCopyUninstallCLI: {
                            if let item = store.resultsByID[snapshot.id] {
                                store.copyCLICommand(for: item, action: .uninstall)
                            }
                        },
                        onCopyPackageName: {
                            if let item = store.resultsByID[snapshot.id] {
                                store.copyPackageName(item)
                            }
                        }
                    )
                    .tag(snapshot.id)
                }
            }
            .listStyle(.inset)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyResultsState: some View {
        let isCatalogEmpty = store.totalCatalogCount == 0
        let hasActiveFilters = store.selectedFilter != .all || !store.searchQuery.isEmpty
        let showQuickSuggestions =
            !isCatalogEmpty && store.installedCount == 0
            && store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return ContentUnavailableView {
            Label(
                isCatalogEmpty
                    ? String(
                        localized: "brew.empty.catalog_not_synced.title",
                        defaultValue: "Local Homebrew Catalog Empty",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.empty.no_matches.title",
                        defaultValue: "No Matching Packages",
                        table: "CoreViews"
                    ),
                systemImage: isCatalogEmpty ? "arrow.down.circle" : "magnifyingglass"
            )
        } description: {
            Text(
                isCatalogEmpty
                    ? String(
                        localized: "brew.empty.catalog_not_synced.body",
                        defaultValue:
                            "Sync the official Homebrew Formula and Cask JSON catalog for instant local FTS5 search.",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.empty.no_matches.body",
                        defaultValue: "Try another Formula or Cask name, clear your filter, or sync the local catalog.",
                        table: "CoreViews"
                    )
            )
        } actions: {
            VStack(spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.xs) {
                    if hasActiveFilters {
                        Button(
                            String(
                                localized: "brew.empty.reset_filters",
                                defaultValue: "Reset Search & Filters",
                                table: "CoreViews"
                            )
                        ) {
                            store.selectedFilter = .all
                            store.applyQuickSearch("")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    Button(
                        String(
                            localized: "brew.action.sync_catalog",
                            defaultValue: "Sync Catalog",
                            table: "CoreViews"
                        )
                    ) {
                        Task { await store.syncCatalog(force: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(store.isSyncingCatalog)
                }

                if showQuickSuggestions {
                    HStack(spacing: RackSpacing.xs) {
                        ForEach(BrewStore.quickSearchSuggestions.prefix(5), id: \.self) { term in
                            Button {
                                store.applyQuickSearch(term)
                            } label: {
                                Text(term)
                                    .font(RackTypography.code)
                                    .padding(.horizontal, RackSpacing.xs)
                                    .padding(.vertical, RackSpacing.xxs)
                                    .background(.quaternary.opacity(0.6), in: Capsule())
                                    .rackTouchHitTarget()
                            }
                            .buttonStyle(RackPlainPressButtonStyle())
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Apps · brew — Light (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .brew
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("Apps · brew — Dark (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .brew
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("Apps · brew — Narrow (920×620)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .brew
    return MainShellView()
        .environment(previewState)
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}

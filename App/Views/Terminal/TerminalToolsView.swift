import RackCore
import SwiftUI

enum TerminalEditorFocusField: Hashable {
    case envName
    case aliasName
}

/// Composition root for `Terminal Tools` managed Zsh configuration.
///
/// Header actions (`Sync shell.zsh` and `.zshrc Fence`) live in `MainShellView`'s single-layer
/// Window Toolbar; the detail canvas stays single-scroll with zero nested vertical `ScrollView`s.
struct TerminalToolsView: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var store: TerminalStore
    @State private var requestedEditorFocus: TerminalEditorFocusField?
    @State private var isSyntaxDiagnosticExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            statusBanners

            if store.isLoading && store.scanResult == nil {
                RackLoadingStateView(
                    String(
                        localized: "terminal.loading",
                        defaultValue: "Scanning Zsh startup chain and managed shell configuration…",
                        table: "AuxViews"
                    )
                )
            } else {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: RackSpacing.lg) {
                            if let scan = store.scanResult {
                                ZshStartupChainCard(scan: scan)
                                    .id(TerminalFocusSection.startupChain)
                            }
                            ShellConfigPreviewCard(store: store)
                            ManagedShellEntriesCard(
                                store: store,
                                requestedFocus: $requestedEditorFocus
                            )
                            ModernPresetsGridCard(
                                store: store,
                                isAppWriteTaskActive: appState.hasActiveWriteTask
                            )
                            .id(TerminalFocusSection.presets)
                        }
                        .padding(RackSpacing.lg)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .onAppear {
                        consumeRequestedFocusSection(using: scrollProxy)
                    }
                    .onChange(of: store.requestedFocusSection) { _, _ in
                        consumeRequestedFocusSection(using: scrollProxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .terminal,
            onRefresh: { await store.refresh() },
            onForegroundRefresh: { await store.refresh() }
        )
        .sheet(item: $store.pendingFenceConfirmation) { pending in
            ZshrcFenceDiffSheet(store: store, pending: pending)
        }
        .sheet(item: $store.pendingPresetInstall) { pending in
            PresetInstallPlanSheet(store: store, pending: pending)
        }
        .sheet(isPresented: $store.isRollbackSheetPresented) {
            ConfigRollbackSheet(appState: appState, onDismiss: { store.isRollbackSheetPresented = false })
        }
    }

    // MARK: - Top Status Banners

    @ViewBuilder
    private var statusBanners: some View {
        if let syntaxError = store.syntaxValidationError {
            let title: String =
                switch store.syntaxValidationErrorTarget {
                case .managedShellScript:
                    String(
                        localized: "terminal.syntax_error.title",
                        defaultValue: "/bin/zsh -n syntax validation failed — existing shell.zsh was kept untouched.",
                        table: "AuxViews"
                    )
                case .targetZshrc:
                    String(
                        localized: "terminal.syntax_error.zshrc_title",
                        defaultValue: "/bin/zsh -n syntax validation failed — target .zshrc was kept untouched.",
                        table: "AuxViews"
                    )
                }

            RackInlineBanner(
                severity: .error,
                style: .topStrip,
                title: title,
                message: syntaxError,
                actionTitle: String(localized: "aux.common.copy", defaultValue: "Copy", table: "AuxViews"),
                onAction: { RackPasteboard.copy(syntaxError) },
                onDismiss: {
                    isSyntaxDiagnosticExpanded = false
                    store.dismissSyntaxError()
                }
            )

            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup(isExpanded: $isSyntaxDiagnosticExpanded) {
                    RackCodeContainer(text: syntaxError, maxHeight: 160)
                        .padding(.top, RackSpacing.xs)
                } label: {
                    Text(
                        String(
                            localized: "terminal.syntax_error.full_output",
                            defaultValue: "Full /bin/zsh -n Diagnostic Output",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, RackSpacing.lg)
                .padding(.vertical, RackSpacing.xs)

                Divider()
            }
            .background(RackSemanticColor.destructive.opacity(0.06))
        }

        if let inventoryWarning = store.inventoryRefreshWarningMessage {
            RackInlineBanner(
                severity: .warning,
                style: .topStrip,
                message: inventoryWarning,
                actionTitle: String(
                    localized: "terminal.action.retry_inventory",
                    defaultValue: "Refresh Homebrew",
                    table: "AuxViews"
                ),
                isActionDisabled: store.isRefreshingInventory || appState.hasActiveWriteTask,
                onAction: {
                    Task { await store.retryInventoryRefreshOnly() }
                },
                onDismiss: {
                    store.dismissInventoryRefreshWarning()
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
                    Task { await store.refresh() }
                }
            )
        }

        if let statusMessage = store.statusBannerMessage {
            RackInlineBanner(
                severity: .success,
                style: .topStrip,
                message: statusMessage,
                actionTitle: store.lastBackupURL == nil
                    ? nil
                    : String(
                        localized: "terminal.action.reveal_backup",
                        defaultValue: "Reveal Backup",
                        table: "AuxViews"
                    ),
                onAction: store.lastBackupURL.map { backupURL in
                    { store.revealInFinder(path: backupURL.path) }
                },
                onDismiss: {
                    store.dismissStatusBanner()
                }
            )
        }
    }

    // MARK: - Section Focus Routing

    private func consumeRequestedFocusSection(using scrollProxy: ScrollViewProxy) {
        guard let target = store.requestedFocusSection else { return }
        store.requestedFocusSection = nil
        if reduceMotion {
            scrollProxy.scrollTo(target, anchor: .top)
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                scrollProxy.scrollTo(target, anchor: .top)
            }
        }
        switch target {
        case .environmentVariables:
            requestedEditorFocus = .envName
        case .aliases:
            requestedEditorFocus = .aliasName
        case .startupChain, .presets:
            break
        }
    }
}

#Preview("Terminal Tools — Light (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .terminal
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("Terminal Tools — Dark (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .terminal
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("Terminal Tools — Narrow (920×620)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .terminal
    return MainShellView()
        .environment(previewState)
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}

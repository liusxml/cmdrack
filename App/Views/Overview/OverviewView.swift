import RackCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.openSettings) private var openSettings

    let store: OverviewStore
    @State private var containerWidth: CGFloat = 900

    var body: some View {
        Group {
            if store.isLoading && !store.hasLoadedOnce {
                RackLoadingStateView(
                    String(
                        localized: "overview.loading.message",
                        defaultValue: "Loading environment status and cached diagnostics…",
                        table: "CoreViews"
                    )
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: RackSpacing.lg) {
                        if let errorMessage = store.recoverableErrorMessage {
                            RackInlineBanner(
                                severity: .warning,
                                style: .insetCard,
                                message: errorMessage,
                                actionTitle: String(
                                    localized: "overview.action.retry",
                                    defaultValue: "Retry",
                                    table: "CoreViews"
                                ),
                                onAction: {
                                    Task { await store.refreshAll() }
                                }
                            )
                        }

                        if let probe = store.probeReport, !probe.isReadyForCoreWorkflows {
                            RackInlineBanner(
                                severity: .warning,
                                style: .insetCard,
                                title: String(
                                    localized: "overview.prereq.banner.title",
                                    defaultValue: "Core Developer Prerequisites Incomplete",
                                    table: "CoreViews"
                                ),
                                message: String(
                                    localized: "overview.prereq.banner.body",
                                    defaultValue:
                                        "Complete Xcode CLT, Homebrew, and vfox setup in the Onboarding wizard to unlock full management.",
                                    table: "CoreViews"
                                ),
                                symbolName: "wrench.and.screwdriver.fill",
                                actionTitle: String(
                                    localized: "overview.prereq.banner.action",
                                    defaultValue: "Continue Setup",
                                    table: "CoreViews"
                                ),
                                actionProminent: true,
                                onAction: {
                                    appState.presentOnboarding()
                                }
                            )
                        }

                        OverviewReadinessStrip(
                            probeReport: store.probeReport,
                            sanitizedHomebrewError: store.sanitizedHomebrewProbeError,
                            proxyMode: store.proxyConfig?.mode ?? .disabled,
                            isOnlineFallback: appState.isOnline,
                            columnCount: containerWidth < 780 ? 2 : 4,
                            onOpenBrew: { appState.navigate(to: .brew()) },
                            onOpenVfox: { appState.navigate(to: .vfox()) },
                            onOpenOnboarding: { appState.presentOnboarding() },
                            onOpenSettings: { openSettings() }
                        )

                        OverviewInventoryBar(
                            installedFormulaCount: store.installedFormulaCount,
                            catalogFormulaCount: store.catalogFormulaCount,
                            installedCaskCount: store.installedCaskCount,
                            catalogCaskCount: store.catalogCaskCount,
                            outdatedCount: store.outdatedCount,
                            vfoxPluginCount: store.vfoxPluginCount,
                            columnCount: containerWidth < 640 ? 2 : 4,
                            onNavigate: { intent in
                                appState.navigate(to: intent)
                            }
                        )

                        OverviewDiagnosticsList(
                            store: store,
                            isAppWriteTaskActive: appState.hasActiveWriteTask,
                            onUpgradeVulnerable: {
                                appState.navigate(to: .brew(filter: .outdated))
                                Task {
                                    await appState.workspaceStores.brew.prepareUpgradeVulnerablePlan(
                                        minSeverity: "high"
                                    )
                                }
                            },
                            onNavigate: { intent in
                                appState.navigate(to: intent)
                            }
                        )

                        OverviewSyncFooter(
                            store: store,
                            columnCount: containerWidth < 760 ? 2 : 4
                        )
                    }
                    .padding(RackSpacing.lg)
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { newWidth in
                    containerWidth = newWidth
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .overview,
            onRefresh: { await store.refreshAll() },
            onForegroundRefresh: { await store.handleForegroundChange() }
        )
    }
}

#Preview("Overview — Light") {
    let previewState = AppShellState.preview()
    OverviewView(store: previewState.workspaceStores.overview)
        .environment(previewState)
        .frame(width: 920, height: 700)
        .preferredColorScheme(.light)
}

#Preview("Overview — Dark") {
    let previewState = AppShellState.preview()
    OverviewView(store: previewState.workspaceStores.overview)
        .environment(previewState)
        .frame(width: 920, height: 700)
        .preferredColorScheme(.dark)
}

import RackCore
import SwiftUI

/// Maintenance preview & execution sheet for `brew autoremove` and `brew cleanup` unified on `RackSheetScaffold`.
///
/// Defaults strictly to safe cleanup (`scrub = false`) and previews reclaimable items before running.
struct BrewMaintenanceSheet: View {
    @Bindable var store: BrewStore
    let isAppWriteTaskActive: Bool

    private var canRunMaintenance: Bool {
        (store.maintenanceRunAutoremove || store.maintenanceRunCleanup)
            && store.hasValidMaintenancePreview
            && !store.isRunningMaintenance
            && !isAppWriteTaskActive
    }

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "brew.maintenance.sheet.title",
                defaultValue: "Homebrew Maintenance",
                table: "CoreViews"
            ),
            subtitle: String(
                localized: "brew.maintenance.sheet.subtitle",
                defaultValue: "Preview unused dependencies and old caches before reclaiming disk space.",
                table: "CoreViews"
            ),
            systemImage: "sparkles",
            sizing: RackSheetSizing(minWidth: 560, idealWidth: 600, minHeight: 440, idealHeight: 500),
            cancel: RackSheetCancelAction(
                String(localized: "brew.plan.sheet.cancel", defaultValue: "Cancel", table: "CoreViews"),
                accessibilityID: "cmdrack.brew.maintenanceCancel",
                isDisabled: store.isRunningMaintenance,
                action: { store.isMaintenanceSheetPresented = false }
            ),
            primary: RackSheetPrimaryAction(
                String(
                    localized: "brew.maintenance.action.run",
                    defaultValue: "Run Maintenance",
                    table: "CoreViews"
                ),
                accessibilityID: "cmdrack.brew.maintenanceRun",
                isDisabled: !canRunMaintenance,
                isSubmitting: store.isRunningMaintenance,
                action: { store.runSelectedMaintenance() }
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if let errorMessage = store.maintenanceErrorMessage {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        message: errorMessage,
                        actionTitle: String(
                            localized: "brew.action.retry",
                            defaultValue: "Retry",
                            table: "CoreViews"
                        ),
                        onAction: { store.scheduleMaintenancePreviewReload() }
                    )
                }

                optionsCard
                previewCard
            }
        }
        .onChange(of: store.maintenanceScrubCache) { _, _ in
            store.scheduleMaintenancePreviewReload()
        }
    }

    private var optionsCard: some View {
        let preview = store.maintenancePreview
        let autoremoveCount = preview?.autoremovePackages.count ?? 0
        let cleanupCount = preview?.cleanupEntries.count ?? 0

        return RackSectionCard(
            title: String(
                localized: "brew.maintenance.section.options",
                defaultValue: "Maintenance Tasks",
                table: "CoreViews"
            ),
            systemImage: "checklist"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.sm) {
                    Toggle(
                        String(
                            localized: "brew.maintenance.option.autoremove",
                            defaultValue: "Remove Unused Dependencies",
                            table: "CoreViews"
                        ),
                        isOn: $store.maintenanceRunAutoremove
                    )
                    .toggleStyle(.checkbox)

                    Spacer(minLength: RackSpacing.xs)

                    if preview != nil {
                        RackStatusBadge(
                            autoremoveCount > 0
                                ? String(
                                    localized: "brew.maintenance.count.formulae",
                                    defaultValue: "\(autoremoveCount) Formulae",
                                    table: "CoreViews"
                                )
                                : String(
                                    localized: "brew.maintenance.count.none",
                                    defaultValue: "None",
                                    table: "CoreViews"
                                ),
                            tone: autoremoveCount > 0 ? .warning : .neutral
                        )
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    HStack(spacing: RackSpacing.sm) {
                        Toggle(
                            String(
                                localized: "brew.maintenance.option.cleanup",
                                defaultValue: "Clean Old Versions & Cache",
                                table: "CoreViews"
                            ),
                            isOn: $store.maintenanceRunCleanup
                        )
                        .toggleStyle(.checkbox)

                        Spacer(minLength: RackSpacing.xs)

                        if preview != nil {
                            RackStatusBadge(
                                cleanupCount > 0
                                    ? String(
                                        localized: "brew.maintenance.count.items",
                                        defaultValue: "\(cleanupCount) items",
                                        table: "CoreViews"
                                    )
                                    : String(
                                        localized: "brew.maintenance.count.none",
                                        defaultValue: "None",
                                        table: "CoreViews"
                                    ),
                                tone: cleanupCount > 0 ? .accent : .neutral
                            )
                        }
                    }

                    Toggle(
                        String(
                            localized: "brew.maintenance.option.scrub",
                            defaultValue: "Scrub cached downloads for uninstalled packages",
                            table: "CoreViews"
                        ),
                        isOn: $store.maintenanceScrubCache
                    )
                    .toggleStyle(.checkbox)
                    .disabled(!store.maintenanceRunCleanup || store.isLoadingMaintenancePreview)
                    .padding(.leading, RackSpacing.lg)

                    Text(
                        String(
                            localized: "brew.maintenance.option.scrub_help",
                            defaultValue:
                                "Off by default. Standard cleanup removes cached downloads older than 120 days. Enabling scrub also removes cached downloads for packages that are no longer installed, while keeping downloads for installed packages.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, RackSpacing.lg)
                }
            }
        }
    }

    private var previewCard: some View {
        RackSectionCard(
            title: String(
                localized: "brew.maintenance.section.preview",
                defaultValue: "Dry-Run Preview",
                table: "CoreViews"
            ),
            systemImage: "doc.text.magnifyingglass",
            trailing: {
                Button {
                    store.scheduleMaintenancePreviewReload()
                } label: {
                    Label(
                        String(
                            localized: "brew.maintenance.action.refresh_preview",
                            defaultValue: "Refresh",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.clockwise"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isLoadingMaintenancePreview)
            }
        ) {
            if store.isLoadingMaintenancePreview {
                HStack(spacing: RackSpacing.xs) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        String(
                            localized: "brew.maintenance.loading_preview",
                            defaultValue: "Scanning unused dependencies and cache files…",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, RackSpacing.sm)
            } else {
                RackCodeContainer(
                    text: store.sanitizedMaintenancePreviewOutput,
                    emptyPlaceholder: String(
                        localized: "brew.maintenance.preview_empty",
                        defaultValue: "Nothing to remove or clean right now.",
                        table: "CoreViews"
                    ),
                    minHeight: 120,
                    axes: .horizontal
                )
            }
        }
    }
}

#Preview("Brew Maintenance Sheet") {
    let previewState = AppShellState.preview()
    let store = previewState.workspaceStores.brew
    BrewMaintenanceSheet(store: store, isAppWriteTaskActive: false)
        .task {
            await store.activate(with: previewState)
            await store.loadMaintenancePreview()
        }
}

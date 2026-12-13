import SwiftUI

/// Compact single-row scope bar for `Apps · brew` (`All / Formula / Cask / Installed / Outdated`).
///
/// Catalog counts and search latency live in the window `.navigationSubtitle` so all 5 filter
/// chips stay visible without clipping even at the `920×620` minimum window size.
/// Reserves the trailing slot for Phase 6 conditional `Upgrade All…`.
struct BrewScopeBar: View {
    @Bindable var store: BrewStore
    let isAppWriteTaskActive: Bool

    var body: some View {
        RackScopeBar(
            items: BrewFilterCategory.allCases,
            selection: $store.selectedFilter,
            title: \.title,
            count: { category in
                if category == .outdated && store.outdatedCount > 0 {
                    return store.outdatedCount
                }
                return nil
            },
            accessibilityID: \.accessibilityID
        ) {
            if store.selectedFilter == .outdated && store.outdatedCount > 0 {
                Button {
                    Task { await store.prepareUpgradeAllPlan() }
                } label: {
                    Label(
                        String(
                            localized: "brew.action.upgrade_all",
                            defaultValue: "Upgrade All…",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.up.circle.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isPlanningMutation || store.isExecutingMutation || isAppWriteTaskActive)
                .accessibilityIdentifier("cmdrack.brew.upgradeAll")
            }
        }
    }
}

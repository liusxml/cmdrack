import SwiftUI

/// Compact single-row scope bar for `Apps · brew` (`All / Formula / Cask / Installed / Outdated`).
///
/// Catalog counts and search latency live in the window `.navigationSubtitle` so all 5 filter
/// chips stay visible without clipping even at the `920×620` minimum window size.
/// Reserves the trailing slot for Phase 6 conditional `Upgrade All…`.
struct BrewScopeBar: View {
    @Bindable var store: BrewStore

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
            // Reserved slot (Phase 6 / v0.1.5): conditional `Upgrade All…` when
            // `store.selectedFilter == .outdated && store.outdatedCount > 0`.
            EmptyView()
        }
    }
}

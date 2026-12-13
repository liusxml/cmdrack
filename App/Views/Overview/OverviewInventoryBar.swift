import SwiftUI

/// Zone 2a of Overview: 4 compact clickable KPI tiles routing via typed `AppNavigationIntent`.
///
/// Numbers render in high-contrast `.primary` (`RackTypography.kpiNumber`), pairing actionable
/// `Outdated > 0` with a double-coded warning glyph so status never depends on low-contrast text tint.
struct OverviewInventoryBar: View {
    let installedFormulaCount: Int
    let catalogFormulaCount: Int
    let installedCaskCount: Int
    let catalogCaskCount: Int
    let outdatedCount: Int
    let vfoxPluginCount: Int
    let columnCount: Int
    let onNavigate: (AppNavigationIntent) -> Void

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: RackSpacing.sm), count: max(1, columnCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            Text(
                String(
                    localized: "overview.section.inventory",
                    defaultValue: "Installed & Outdated Summary",
                    table: "CoreViews"
                )
            )
            .font(RackTypography.sectionTitle)

            LazyVGrid(columns: columns, spacing: RackSpacing.sm) {
                OverviewMetricTile(
                    title: String(
                        localized: "overview.metric.formulae",
                        defaultValue: "Installed Formulae",
                        table: "CoreViews"
                    ),
                    value: installedFormulaCount,
                    subtitle: String(
                        localized: "overview.metric.catalog_total",
                        defaultValue: "\(catalogFormulaCount) in local catalog",
                        table: "CoreViews"
                    ),
                    isHighlightedWarning: false
                ) {
                    onNavigate(.brew(filter: .formula))
                }

                OverviewMetricTile(
                    title: String(
                        localized: "overview.metric.casks",
                        defaultValue: "Installed Casks",
                        table: "CoreViews"
                    ),
                    value: installedCaskCount,
                    subtitle: String(
                        localized: "overview.metric.catalog_total",
                        defaultValue: "\(catalogCaskCount) in local catalog",
                        table: "CoreViews"
                    ),
                    isHighlightedWarning: false
                ) {
                    onNavigate(.brew(filter: .cask))
                }

                OverviewMetricTile(
                    title: String(
                        localized: "overview.metric.outdated",
                        defaultValue: "Outdated Packages",
                        table: "CoreViews"
                    ),
                    value: outdatedCount,
                    subtitle: outdatedCount > 0
                        ? String(
                            localized: "overview.metric.outdated_action",
                            defaultValue: "Review updates in Apps · brew",
                            table: "CoreViews"
                        )
                        : String(
                            localized: "overview.metric.up_to_date",
                            defaultValue: "Everything up to date",
                            table: "CoreViews"
                        ),
                    isHighlightedWarning: outdatedCount > 0
                ) {
                    onNavigate(.brew(filter: .outdated))
                }

                OverviewMetricTile(
                    title: String(
                        localized: "overview.metric.vfox_plugins",
                        defaultValue: "vfox Registry Plugins",
                        table: "CoreViews"
                    ),
                    value: vfoxPluginCount,
                    subtitle: String(
                        localized: "overview.metric.vfox_subtitle",
                        defaultValue: "Manage language SDKs in vfox",
                        table: "CoreViews"
                    ),
                    isHighlightedWarning: false
                ) {
                    onNavigate(.vfox())
                }
            }
        }
    }
}

private struct OverviewMetricTile: View {
    let title: String
    let value: Int
    let subtitle: String
    let isHighlightedWarning: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                HStack(spacing: RackSpacing.xxs) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: RackSpacing.xxs)

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xs) {
                    Text(value, format: .number)
                        .font(RackTypography.kpiNumber)
                        .foregroundStyle(.primary)

                    if isHighlightedWarning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(RackSemanticColor.warning)
                            .accessibilityHidden(true)
                    }
                }

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RackSpacing.sm)
        }
        .buttonStyle(RackInteractiveCardButtonStyle())
    }
}

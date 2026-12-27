import RackCore
import SwiftUI

/// Zone 3 of Overview: compact sync-freshness footer strip (zero color-only dots).
struct OverviewSyncFooter: View {
    let store: OverviewStore
    let columnCount: Int

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: RackSpacing.sm), count: max(1, columnCount))
    }

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "overview.section.sync_state",
                defaultValue: "Local Catalog & Index Freshness",
                table: "CoreViews"
            ),
            systemImage: "clock.arrow.circlepath",
            trailing: {
                Button {
                    Task { await store.syncAllCatalogs() }
                } label: {
                    HStack(spacing: RackSpacing.xxs) {
                        if store.isSyncingCatalogs {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(
                            String(
                                localized: "overview.sync.sync_all",
                                defaultValue: "Sync All Catalogs",
                                table: "CoreViews"
                            )
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(store.isSyncingCatalogs)
            }
        ) {
            LazyVGrid(columns: columns, spacing: RackSpacing.sm) {
                ForEach(SyncSource.allCases, id: \.rawValue) { source in
                    OverviewSyncSourceCell(
                        source: source,
                        record: store.syncState(for: source),
                        sanitizedError: store.sanitizedSyncError(for: source)
                    )
                }
            }
        }
    }
}

private struct OverviewSyncSourceCell: View {
    let source: SyncSource
    let record: SyncStateRecord?
    let sanitizedError: String?

    var body: some View {
        let hasError = sanitizedError != nil
        let isSynced = record?.lastOKAt != nil
        let statusSymbol = hasError ? "exclamationmark.triangle.fill" : (isSynced ? "checkmark.circle.fill" : "clock")
        let statusColor: Color =
            hasError ? RackSemanticColor.warning : (isSynced ? RackSemanticColor.success : .secondary)

        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            HStack(spacing: RackSpacing.xxs) {
                Image(systemName: statusSymbol)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)

                Text(sourceTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: RackSpacing.xxs)

                if let count = record?.recordCount, count > 0 {
                    Text(count, format: .number)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            if let lastOK = record?.lastOKAt {
                Text(
                    String(
                        localized: "overview.sync.synced_relative",
                        defaultValue: "Synced \(lastOK.formatted(.relative(presentation: .named)))",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            } else {
                Text(
                    String(
                        localized: "overview.sync.never",
                        defaultValue: "Not synced yet",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }

            if let sanitizedError {
                Text(sanitizedError)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            } else if record?.schemaFallbackUsed == true {
                HStack(spacing: RackSpacing.xxs) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(RackSemanticColor.warning)
                        .accessibilityHidden(true)
                    Text(
                        String(
                            localized: "overview.sync.fallback_used",
                            defaultValue: "CLI fallback used",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceTitle: String {
        switch source {
        case .brewFormula:
            String(localized: "overview.sync.source.formula", defaultValue: "Homebrew Formula", table: "CoreViews")
        case .brewCask:
            String(localized: "overview.sync.source.cask", defaultValue: "Homebrew Cask", table: "CoreViews")
        case .brewPackages:
            String(
                localized: "overview.sync.source.packages",
                defaultValue: "Homebrew Packages",
                table: "CoreViews"
            )
        case .brewAdvisories:
            String(
                localized: "overview.sync.source.advisories",
                defaultValue: "Homebrew Advisories",
                table: "CoreViews"
            )
        case .brewInstalled:
            String(
                localized: "overview.sync.source.installed",
                defaultValue: "Homebrew Installed",
                table: "CoreViews"
            )
        case .vfoxRegistry:
            String(localized: "overview.sync.source.vfox", defaultValue: "vfox Registry", table: "CoreViews")
        }
    }
}

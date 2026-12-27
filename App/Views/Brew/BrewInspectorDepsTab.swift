import RackCore
import SwiftUI

struct BrewInspectorDepsTab: View {
    let store: BrewStore
    let result: BrewSearchResult

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            if let detail = store.selectedDetail, !detail.dependencies.isEmpty {
                RackSectionCard(
                    title: String(
                        localized: "brew.inspector.section.dependencies",
                        defaultValue: "Dependencies (\(detail.dependencies.count))",
                        table: "CoreViews"
                    ),
                    systemImage: "point.3.connected.trianglepath.dotted"
                ) {
                    Text(detail.dependencies.joined(separator: ", "))
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(
                    String(
                        localized: "brew.inspector.deps.empty",
                        defaultValue: "No declared dependencies.",
                        table: "BrewInspector"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if result.record.kind == .formula && result.isInstalled
                && (store.isLoadingRequiredBy || !store.selectedRequiredBy.isEmpty)
            {
                RackSectionCard(
                    title: String(
                        localized: "brew.inspector.section.required_by",
                        defaultValue: "Required By (\(store.selectedRequiredBy.count))",
                        table: "CoreViews"
                    ),
                    systemImage: "arrow.triangle.pull"
                ) {
                    if store.isLoadingRequiredBy {
                        HStack(spacing: RackSpacing.xs) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                String(
                                    localized: "brew.inspector.required_by.loading",
                                    defaultValue: "Checking installed reverse dependents…",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(store.selectedRequiredBy.joined(separator: ", "))
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

import RackCore
import SwiftUI

struct BrewInspectorInfoTab: View {
    let store: BrewStore

    var body: some View {
        if let detail = store.selectedDetail {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                metadataCard(detail: detail)

                if !detail.appPaths.isEmpty {
                    appPathsCard(paths: detail.appPaths)
                }

                if let sanitizedCaveats = store.sanitizedSelectedDetailCaveats {
                    caveatsCard(sanitizedCaveats: sanitizedCaveats)
                }
            }
        }
    }

    private func metadataCard(detail: BrewPackageDetail) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.metadata",
                defaultValue: "Package Metadata",
                table: "CoreViews"
            ),
            systemImage: "info.circle"
        ) {
            Grid(alignment: .leading, horizontalSpacing: RackSpacing.md, verticalSpacing: RackSpacing.xs) {
                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.version",
                            defaultValue: "Latest Version",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(detail.version.isEmpty ? "—" : detail.version)
                        .font(RackTypography.code)
                        .textSelection(.enabled)
                }

                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.installed",
                            defaultValue: "Installed",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(
                        detail.installedVersions.isEmpty
                            ? String(
                                localized: "brew.inspector.not_installed",
                                defaultValue: "Not installed",
                                table: "CoreViews"
                            )
                            : detail.installedVersions.joined(separator: ", ")
                    )
                    .font(RackTypography.code)
                    .textSelection(.enabled)
                }

                if !detail.homepage.isEmpty {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.homepage",
                                defaultValue: "Homepage",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if let homepageURL = RackURLValidator.validatedHTTPURL(from: detail.homepage) {
                            Link(detail.homepage, destination: homepageURL)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if let sanitizedHomepage = store.sanitizedSelectedDetailHomepage {
                            Text(sanitizedHomepage)
                                .font(RackTypography.code)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }

                if let installedOnRequest = detail.installedOnRequest {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.install_type",
                                defaultValue: "Install Type",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            installedOnRequest
                                ? String(
                                    localized: "brew.inspector.install_type.leaf",
                                    defaultValue: "Top-Level (Leaf)",
                                    table: "CoreViews"
                                )
                                : String(
                                    localized: "brew.inspector.install_type.dependency",
                                    defaultValue: "Installed as Dependency",
                                    table: "CoreViews"
                                )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.pinned {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.pinned",
                                defaultValue: "Upgrade Pin",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        let pinValue =
                            if let pinnedVersion = detail.pinnedVersion, !pinnedVersion.isEmpty {
                                String(
                                    localized: "brew.inspector.badge.pinned_version",
                                    defaultValue: "Pinned (\(pinnedVersion))",
                                    table: "CoreViews"
                                )
                            } else {
                                String(
                                    localized: "brew.inspector.badge.pinned",
                                    defaultValue: "Pinned",
                                    table: "CoreViews"
                                )
                            }
                        Text(pinValue)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                }

                if detail.hasService {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.service",
                                defaultValue: "Background Service",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.service.available",
                                defaultValue: "Supported",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.kegOnly {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.keg_only",
                                defaultValue: "PATH Linking",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.keg_only.value",
                                defaultValue: "Keg-Only (not linked into PATH)",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.autoUpdates {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.auto_updates",
                                defaultValue: "Auto-Updates",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.auto_updates.value",
                                defaultValue: "Managed by App",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    private func appPathsCard(paths: [String]) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.app_paths",
                defaultValue: "Installed App Bundles",
                table: "CoreViews"
            ),
            systemImage: "app.badge.checkmark"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                ForEach(paths, id: \.self) { appPath in
                    Text(appPath)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func caveatsCard(sanitizedCaveats: String) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.caveats",
                defaultValue: "Caveats (Sanitized)",
                table: "CoreViews"
            ),
            systemImage: "text.alignleft"
        ) {
            RackCodeContainer(text: sanitizedCaveats, axes: .horizontal)
        }
    }
}

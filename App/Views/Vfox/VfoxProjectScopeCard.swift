import RackCore
import SwiftUI

/// Stage 2 Card B: non-blocking `.fileImporter` project `.vfox.toml` selector and recent projects list.
///
/// Reserves a slot for Phase 6 conditional `Install Project SDKs` (`vfox install --all --yes`).
struct VfoxProjectScopeCard: View {
    let pluginRow: VfoxPluginRowItem
    let selectedProjectURL: URL?
    let selectedRemoteVersion: String?
    let missingProjectSDKCount: Int
    let canInstallProjectSDKs: Bool
    let isSyncingProjectSDKs: Bool
    let isBusy: Bool
    let recentProjects: [RecentProjectRecord]
    let onChooseFolder: () -> Void
    let onClearProject: () -> Void
    let onInstallProjectSDKs: () -> Void
    let onSelectRecent: (String) -> Void
    let onRemoveRecent: (String) -> Void
    let onCopyPath: (String) -> Void

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "vfox.project.title",
                defaultValue: "Project .vfox.toml Scope",
                table: "CoreViews"
            ),
            systemImage: "folder.badge.gearshape",
            subtitle: String(
                localized: "vfox.project.subtitle",
                defaultValue:
                    "Select a project folder to inspect active .vfox.toml constraints and bind versions with vfox use -p.",
                table: "CoreViews"
            ),
            trailing: {
                Button(action: onChooseFolder) {
                    Label(
                        String(
                            localized: "vfox.project.choose_folder",
                            defaultValue: "Choose Folder…",
                            table: "CoreViews"
                        ),
                        systemImage: "folder"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("cmdrack.vfox.chooseProject")
            }
        ) {
            if let projectURL = selectedProjectURL {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    HStack(spacing: RackSpacing.xs) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(RackSemanticColor.accent)
                            .accessibilityHidden(true)

                        Text(projectURL.path)
                            .font(RackTypography.code)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        Spacer(minLength: RackSpacing.xs)

                        if canInstallProjectSDKs || isSyncingProjectSDKs {
                            Button(action: onInstallProjectSDKs) {
                                HStack(spacing: RackSpacing.xxs) {
                                    if isSyncingProjectSDKs {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "arrow.down.circle.fill")
                                    }
                                    Text(
                                        String(
                                            localized: "vfox.project.install_all",
                                            defaultValue: "Install Project SDKs",
                                            table: "CoreViews"
                                        )
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isBusy)
                            .accessibilityIdentifier("cmdrack.vfox.installProjectSDKs")
                        }

                        Button(
                            String(localized: "vfox.project.clear", defaultValue: "Clear", table: "CoreViews"),
                            action: onClearProject
                        )
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, RackSpacing.sm)
                    .padding(.vertical, RackSpacing.xs)
                    .background(RackSemanticColor.accent.opacity(0.10), in: RackRadius.controlShape)

                    if missingProjectSDKCount > 0 {
                        Text(
                            String(
                                localized: "vfox.project.missing_sdks_hint",
                                defaultValue:
                                    "\(missingProjectSDKCount) SDK version(s) declared in .vfox.toml are not yet installed locally.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if !recentProjects.isEmpty {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    Text(
                        String(
                            localized: "vfox.project.recent",
                            defaultValue: "Recent Projects",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                    ForEach(recentProjects.prefix(5), id: \.path) { recent in
                        let isSelected = selectedProjectURL?.path == recent.path
                        HStack(spacing: RackSpacing.xs) {
                            Button {
                                onSelectRecent(recent.path)
                            } label: {
                                HStack(spacing: RackSpacing.xs) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "clock")
                                        .font(.caption)
                                        .foregroundStyle(isSelected ? RackSemanticColor.accent : .secondary)
                                        .accessibilityHidden(true)
                                    Text(recent.path)
                                        .font(RackTypography.code)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, RackSpacing.xs)
                                .rackTouchHitTarget()
                            }
                            .buttonStyle(RackPlainPressButtonStyle())

                            Button {
                                onRemoveRecent(recent.path)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .rackTouchHitTarget()
                            }
                            .buttonStyle(RackPlainPressButtonStyle())
                            .accessibilityLabel(
                                String(
                                    localized: "vfox.project.remove_recent",
                                    defaultValue: "Remove recent project",
                                    table: "CoreViews"
                                )
                            )
                        }
                        .background(.quaternary.opacity(0.24), in: RackRadius.controlShape)
                        .contextMenu {
                            Button {
                                onSelectRecent(recent.path)
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.project.use_recent",
                                        defaultValue: "Use This Project",
                                        table: "CoreViews"
                                    ),
                                    systemImage: "checkmark.circle"
                                )
                            }

                            Button {
                                onCopyPath(recent.path)
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.action.copy_path",
                                        defaultValue: "Copy Path",
                                        table: "CoreViews"
                                    ),
                                    systemImage: "doc.on.doc"
                                )
                            }

                            Divider()

                            Button(role: .destructive) {
                                onRemoveRecent(recent.path)
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.project.remove_recent",
                                        defaultValue: "Remove recent project",
                                        table: "CoreViews"
                                    ),
                                    systemImage: "trash"
                                )
                            }
                        }
                    }
                }
            }

            if let selectedVersion = selectedRemoteVersion,
                let local = pluginRow.localEntry,
                local.installedVersions.contains(selectedVersion),
                selectedProjectURL != nil
            {
                Text(
                    String(
                        localized: "vfox.project.ready_tip",
                        defaultValue: "Click 'Bind to Project' on any installed version above to update .vfox.toml.",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}

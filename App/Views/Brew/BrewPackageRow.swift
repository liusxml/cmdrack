import RackCore
import SwiftUI

/// Unary row view (`50–54 pt`, max 2 lines) inside `BrewCenterView`'s native `List(selection:)`.
///
/// Keeps a single top-level `HStack` so SwiftUI's `List` templating fast path applies.
struct BrewPackageRow: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.controlActiveState) private var controlActiveState

    let item: BrewSearchResult
    let sanitizedDescription: String
    let resolvedHomepageURL: URL?
    let isSelected: Bool
    let isBusy: Bool
    let isPinning: Bool
    let onPlanMutation: (BrewMutationAction) -> Void
    let onTogglePin: () -> Void
    let onCopyPrimaryCLI: () -> Void
    let onCopyUninstallCLI: () -> Void
    let onCopyPackageName: () -> Void

    private var isActiveSelection: Bool {
        isSelected && controlActiveState == .key
    }

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.sm) {
            Image(systemName: item.record.kind == .cask ? "macwindow" : "terminal")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: RackSpacing.xs) {
                    Text(item.record.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(item.record.kind == .cask ? "Cask" : "Formula")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(.quaternary, in: Capsule())

                    if item.record.runtimeOwner == "vfox" {
                        RackStatusBadge("vfox", tone: .warning, systemImage: "wrench.and.screwdriver")
                    }

                    if item.record.hasPkgArtifact {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(isActiveSelection ? .white : RackSemanticColor.warning)
                            .help(
                                String(
                                    localized: "brew.badge.pkg_elevation_help",
                                    defaultValue: "Contains .pkg installer (administrator authentication required)",
                                    table: "CoreViews"
                                )
                            )
                            .accessibilityLabel(
                                String(
                                    localized: "brew.badge.pkg_elevation_help",
                                    defaultValue: "Contains .pkg installer (administrator authentication required)",
                                    table: "CoreViews"
                                )
                            )
                    }

                    if item.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(isActiveSelection ? .white : .secondary)
                            .help(
                                String(
                                    localized: "brew.badge.pinned_help",
                                    defaultValue: "Pinned (skipped during Homebrew upgrades)",
                                    table: "CoreViews"
                                )
                            )
                            .accessibilityLabel(
                                String(
                                    localized: "brew.badge.pinned_help",
                                    defaultValue: "Pinned (skipped during Homebrew upgrades)",
                                    table: "CoreViews"
                                )
                            )
                    }
                }

                if !sanitizedDescription.isEmpty {
                    Text(sanitizedDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: RackSpacing.xs)

            VStack(alignment: .trailing, spacing: 2) {
                if let installedVersion = item.installedVersion {
                    Text(installedVersion)
                        .font(RackTypography.code)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else if !item.record.version.isEmpty {
                    Text(item.record.version)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if item.outdated {
                    HStack(spacing: RackSpacing.xxs) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(isActiveSelection ? .white : RackSemanticColor.warning)
                            .accessibilityHidden(true)
                        Text(
                            String(
                                localized: "brew.badge.outdated",
                                defaultValue: "Outdated",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                } else if item.isInstalled {
                    HStack(spacing: RackSpacing.xxs) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(isActiveSelection ? .white : RackSemanticColor.success)
                            .accessibilityHidden(true)
                        Text(
                            String(
                                localized: "brew.badge.installed",
                                defaultValue: "Installed",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 46)
        .accessibilityIdentifier("cmdrack.brew.row.\(item.record.token)")
        .contextMenu {
            rowContextMenu
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        if !item.isInstalled {
            Button {
                onPlanMutation(.install)
            } label: {
                Label(
                    String(localized: "brew.action.install", defaultValue: "Install…", table: "CoreViews"),
                    systemImage: "arrow.down.circle"
                )
            }
            .disabled(isBusy || item.record.disabled)
        } else {
            if item.outdated {
                Button {
                    onPlanMutation(.upgrade)
                } label: {
                    Label(
                        String(localized: "brew.action.upgrade", defaultValue: "Upgrade…", table: "CoreViews"),
                        systemImage: "arrow.up.circle"
                    )
                }
                .disabled(isBusy)
            }

            Button {
                onPlanMutation(.reinstall)
            } label: {
                Label(
                    String(localized: "brew.action.reinstall", defaultValue: "Reinstall…", table: "CoreViews"),
                    systemImage: "arrow.clockwise"
                )
            }
            .disabled(isBusy)

            Button(action: onTogglePin) {
                Label(
                    item.pinned
                        ? String(localized: "brew.action.unpin", defaultValue: "Unpin", table: "CoreViews")
                        : String(localized: "brew.action.pin", defaultValue: "Pin", table: "CoreViews"),
                    systemImage: item.pinned ? "pin.slash" : "pin"
                )
            }
            .disabled(isBusy || isPinning)

            Divider()

            Button(role: .destructive) {
                onPlanMutation(.uninstall)
            } label: {
                Label(
                    String(localized: "brew.action.uninstall", defaultValue: "Uninstall…", table: "CoreViews"),
                    systemImage: "trash"
                )
            }
            .disabled(isBusy)
        }

        Divider()

        Button(action: onCopyPrimaryCLI) {
            Label(
                String(localized: "brew.action.copy_cli", defaultValue: "Copy CLI", table: "CoreViews"),
                systemImage: "doc.on.doc"
            )
        }

        if item.isInstalled {
            Button(action: onCopyUninstallCLI) {
                Label(
                    String(
                        localized: "brew.action.copy_uninstall_cli",
                        defaultValue: "Copy Uninstall Command",
                        table: "CoreViews"
                    ),
                    systemImage: "terminal"
                )
            }
        }

        Button(action: onCopyPackageName) {
            Label(
                String(
                    localized: "brew.action.copy_package_name",
                    defaultValue: "Copy Package Name",
                    table: "CoreViews"
                ),
                systemImage: "textformat"
            )
        }

        if let homepageURL = resolvedHomepageURL {
            Divider()
            Button {
                openURL(homepageURL)
            } label: {
                Label(
                    String(localized: "brew.action.open_homepage", defaultValue: "Open Homepage", table: "CoreViews"),
                    systemImage: "safari"
                )
            }
        }
    }
}

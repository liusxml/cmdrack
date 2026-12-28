import RackCore
import SwiftUI

/// Unary row view (`50–54 pt`, max 2 lines) inside `BrewCenterView`'s native `List(selection:)`.
///
/// Consumes an immutable `Equatable` `BrewRowSnapshot` and relies on native AppKit selection
/// highlighting via `List(selection:)` + `.tag(snapshot.id)` instead of `isSelected` flags.
struct BrewPackageRow: View {
    @Environment(\.openURL) private var openURL

    let snapshot: BrewRowSnapshot
    let isBusy: Bool
    let isPinning: Bool
    let onPlanMutation: (BrewMutationAction) -> Void
    let onTogglePin: () -> Void
    let onCopyPrimaryCLI: () -> Void
    let onCopyUninstallCLI: () -> Void
    let onCopyPackageName: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.sm) {
            Image(systemName: snapshot.kind == .cask ? "macwindow" : "terminal")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: RackSpacing.xs) {
                    Text(snapshot.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(verbatim: snapshot.kind == .cask ? "Cask" : "Formula")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(.quaternary, in: Capsule())

                    if snapshot.runtimeOwner == "vfox" {
                        RackStatusBadge("vfox", tone: .warning, systemImage: "wrench.and.screwdriver")
                    }

                    if snapshot.hasService {
                        RackStatusBadge(
                            String(localized: "brew.badge.service", defaultValue: "Service", table: "BrewOps"),
                            tone: .accent,
                            systemImage: "gearshape.2"
                        )
                    }

                    if snapshot.hasPkgArtifact {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(RackSemanticColor.warning)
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

                    if snapshot.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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

                if !snapshot.sanitizedDescription.isEmpty {
                    Text(snapshot.sanitizedDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: RackSpacing.xs)

            VStack(alignment: .trailing, spacing: 2) {
                if !snapshot.displayVersion.isEmpty {
                    Text(snapshot.displayVersion)
                        .font(RackTypography.code)
                        .foregroundStyle(snapshot.isVersionInstalled ? .primary : .secondary)
                        .lineLimit(1)
                }

                if snapshot.outdated {
                    HStack(spacing: RackSpacing.xxs) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(RackSemanticColor.warning)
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
                } else if snapshot.isInstalled {
                    HStack(spacing: RackSpacing.xxs) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(RackSemanticColor.success)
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
        .accessibilityIdentifier("cmdrack.brew.row.\(snapshot.token)")
        .contextMenu {
            rowContextMenu
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        if !snapshot.isInstalled {
            Button {
                onPlanMutation(.install)
            } label: {
                Label(
                    String(localized: "brew.action.install", defaultValue: "Install…", table: "CoreViews"),
                    systemImage: "arrow.down.circle"
                )
            }
            .disabled(isBusy || snapshot.disabled)
        } else {
            if snapshot.outdated {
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
                    snapshot.pinned
                        ? String(localized: "brew.action.unpin", defaultValue: "Unpin", table: "CoreViews")
                        : String(localized: "brew.action.pin", defaultValue: "Pin", table: "CoreViews"),
                    systemImage: snapshot.pinned ? "pin.slash" : "pin"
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

        if snapshot.isInstalled {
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

        if let homepageURL = snapshot.homepageURL {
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

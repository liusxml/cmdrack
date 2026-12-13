import AppKit
import RackCore
import SwiftUI

/// Compact native `List` row for a single Quick Launch short alias.
///
/// Reads precomputed `appExists` from `QuickLaunchStore.appExistsByPath` (zero main-thread disk I/O),
/// keeps `>= 8 pt` spacing between trailing controls, and exposes secondary actions through an
/// explicit `…` `Menu` plus full `.contextMenu`.
struct QuickLaunchAliasRow: View {
    @Environment(\.controlActiveState) private var controlActiveState

    let entry: LaunchAlias
    let icon: NSImage
    let appExists: Bool
    let isSelected: Bool
    let isBusy: Bool
    let onToggleEnabled: @MainActor (Bool) async -> Void
    let onToggleSyncZsh: @MainActor (Bool) async -> Void
    let onLaunch: () -> Void
    let onEdit: () -> Void
    let onReveal: () -> Void
    let onCopyAlias: () -> Void
    let onDelete: () -> Void

    private var isActiveSelection: Bool {
        isSelected && controlActiveState == .key
    }

    var body: some View {
        HStack(spacing: RackSpacing.sm) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
                .opacity(entry.enabled ? 1.0 : 0.45)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                HStack(spacing: RackSpacing.xs) {
                    Text(entry.alias)
                        .font(.callout.monospaced().weight(.bold))
                        .padding(.horizontal, RackSpacing.xs)
                        .padding(.vertical, 2)
                        .background(aliasPillFill, in: Capsule())
                        .foregroundStyle(aliasPillForeground)

                    Text(QuickLaunchStore.displayName(forTargetPath: entry.targetPath))
                        .font(RackTypography.rowTitle)
                        .lineLimit(1)

                    originBadge

                    if !appExists {
                        missingAppBadge
                    }
                }

                Text(entry.targetPath)
                    .font(RackTypography.code)
                    .foregroundStyle(isActiveSelection ? .white.opacity(0.82) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: RackSpacing.sm)

            HStack(spacing: RackSpacing.sm) {
                RackAsyncToggle(
                    String(localized: "quicklaunch.row.enabled", defaultValue: "Enabled", table: "AuxViews"),
                    isOn: entry.enabled,
                    isDisabled: isBusy,
                    onToggle: onToggleEnabled
                )

                RackAsyncToggle(
                    String(localized: "quicklaunch.row.zsh_short", defaultValue: "Zsh", table: "AuxViews"),
                    isOn: entry.syncTerminalFunc,
                    isDisabled: isBusy || !entry.enabled,
                    onToggle: onToggleSyncZsh
                )
                .help(
                    String(
                        localized: "quicklaunch.row.zsh_func",
                        defaultValue: "Zsh Function",
                        table: "AuxViews"
                    )
                )

                Menu {
                    rowActions
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(isActiveSelection ? .white : .secondary)
                        .rackTouchHitTarget()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(
                    String(
                        localized: "quicklaunch.row.more_actions",
                        defaultValue: "More Actions",
                        table: "AuxViews"
                    )
                )
                .accessibilityLabel(
                    String(
                        localized: "quicklaunch.row.more_actions",
                        defaultValue: "More Actions",
                        table: "AuxViews"
                    )
                )
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            rowActions
        }
    }

    @ViewBuilder
    private var rowActions: some View {
        Button {
            onLaunch()
        } label: {
            Label(
                String(
                    localized: "quicklaunch.row.launch_help",
                    defaultValue: "Launch Application",
                    table: "AuxViews"
                ),
                systemImage: "play.fill"
            )
        }
        .disabled(!appExists)

        Button {
            onEdit()
        } label: {
            Label(
                String(
                    localized: "quicklaunch.row.edit_help",
                    defaultValue: "Edit Alias",
                    table: "AuxViews"
                ),
                systemImage: "pencil"
            )
        }
        .disabled(isBusy)

        Button {
            onReveal()
        } label: {
            Label(
                String(
                    localized: "aux.common.reveal_in_finder",
                    defaultValue: "Reveal in Finder",
                    table: "AuxViews"
                ),
                systemImage: "folder"
            )
        }
        .disabled(!appExists)

        Button {
            onCopyAlias()
        } label: {
            Label(
                String(
                    localized: "quicklaunch.row.copy_alias",
                    defaultValue: "Copy Alias",
                    table: "AuxViews"
                ),
                systemImage: "doc.on.doc"
            )
        }

        Divider()

        Button(role: .destructive) {
            onDelete()
        } label: {
            Label(
                String(
                    localized: "quicklaunch.row.delete_help",
                    defaultValue: "Delete Alias",
                    table: "AuxViews"
                ),
                systemImage: "trash"
            )
        }
        .disabled(isBusy)
    }

    private var aliasPillFill: Color {
        if isActiveSelection {
            return .white.opacity(0.22)
        }
        return entry.enabled ? RackSemanticColor.accent.opacity(0.15) : Color.secondary.opacity(0.12)
    }

    private var aliasPillForeground: Color {
        if isActiveSelection {
            return .white
        }
        return entry.enabled ? RackSemanticColor.accent : .secondary
    }

    private var originBadge: some View {
        let label: String =
            if entry.origin == .autoCask, let token = entry.caskToken, !token.isEmpty {
                String(
                    localized: "quicklaunch.origin.auto_cask_token",
                    defaultValue: "Cask: \(token)",
                    table: "AuxViews"
                )
            } else if entry.origin == .autoCask {
                String(localized: "quicklaunch.filter.auto_cask", defaultValue: "Auto Cask", table: "AuxViews")
            } else {
                String(localized: "quicklaunch.filter.manual", defaultValue: "Manual", table: "AuxViews")
            }

        return Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(isActiveSelection ? .white.opacity(0.9) : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                isActiveSelection ? AnyShapeStyle(Color.white.opacity(0.18)) : AnyShapeStyle(.quaternary.opacity(0.65)),
                in: Capsule()
            )
            .lineLimit(1)
    }

    @ViewBuilder
    private var missingAppBadge: some View {
        let label = String(
            localized: "quicklaunch.row.missing_app",
            defaultValue: "App Missing",
            table: "AuxViews"
        )
        if isActiveSelection {
            HStack(spacing: RackSpacing.xxs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(label)
                    .font(RackTypography.badge)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, RackSpacing.xs)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.22), in: Capsule())
        } else {
            RackStatusBadge(label, tone: .warning, systemImage: "exclamationmark.triangle.fill")
        }
    }
}

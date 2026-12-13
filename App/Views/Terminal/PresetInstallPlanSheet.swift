import RackCore
import SwiftUI

/// Unified Homebrew `--dry-run` confirmation sheet for installing a modern terminal/CLI preset.
struct PresetInstallPlanSheet: View {
    @Bindable var store: TerminalStore
    let pending: PendingPresetInstallPlan

    var body: some View {
        let targets = pending.plans.map(\.target).joined(separator: ", ")

        RackSheetScaffold(
            title: String(
                localized: "terminal.preset_sheet.title",
                defaultValue: "Confirm Homebrew Installation: \(pending.preset.displayName)",
                table: "AuxViews"
            ),
            subtitle: String(
                localized: "terminal.preset_sheet.packages",
                defaultValue: "Packages: \(targets)",
                table: "AuxViews"
            ),
            isMonospacedSubtitle: true,
            systemImage: "shippingbox.fill",
            tone: .accent,
            sizing: .standard,
            cancel: RackSheetCancelAction(
                String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"),
                isDisabled: store.isInstallingPreset
            ) {
                store.pendingPresetInstall = nil
            },
            primary: RackSheetPrimaryAction(
                String(
                    localized: "terminal.preset_sheet.confirm",
                    defaultValue: "Install in Terminal Drawer",
                    table: "AuxViews"
                ),
                isDisabled: store.isInstallingPreset,
                isSubmitting: store.isInstallingPreset
            ) {
                store.confirmPendingPresetInstall()
            }
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if pending.requiresElevation {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        message: String(
                            localized: "terminal.preset_sheet.elevation_note",
                            defaultValue:
                                "Administrator authentication may be requested inside the terminal drawer during installation.",
                            table: "AuxViews"
                        ),
                        symbolName: "lock.fill"
                    )
                }

                if pending.preset.id == "starship" && pending.starshipStyle == .plainText {
                    RackInlineBanner(
                        severity: .info,
                        style: .insetCard,
                        message: String(
                            localized: "terminal.preset_sheet.starship_plaintext",
                            defaultValue:
                                "Plain Text preset selected: a backed-up ~/.config/starship.toml without Nerd Font icons will be created.",
                            table: "AuxViews"
                        ),
                        symbolName: "textformat"
                    )
                }

                RackCodeContainer(
                    text: pending.combinedDryRunOutput,
                    minHeight: 130,
                    axes: .horizontal
                )
            }
        }
    }
}

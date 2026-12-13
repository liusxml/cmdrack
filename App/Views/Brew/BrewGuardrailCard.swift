import RackCore
import SwiftUI

/// Runtime-ownership guardrail card directing language runtimes (e.g. `node`, `python`, `go`)
/// to `vfox` while preserving a collapsed explicit Homebrew override disclosure.
///
/// Locked CUJ 3 accessibility identifiers:
/// - `cmdrack.brew.guardrailCard`
/// - `cmdrack.brew.guardrailJumpVfox`
/// - `cmdrack.brew.escapeToggle`
/// - `cmdrack.brew.guardrailBypassInstall`
struct BrewGuardrailCard: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let classification: OwnershipClassification
    @Binding var isEscapeExpanded: Bool
    let isBusy: Bool
    let onJumpToVfox: (String) -> Void
    let onBypassInstall: () -> Void

    var body: some View {
        let plugin = classification.vfoxPlugin ?? "vfox"

        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            HStack(alignment: .top, spacing: RackSpacing.sm) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(RackSemanticColor.warning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    Text(
                        String(
                            localized: "brew.guardrail.title",
                            defaultValue: "Recommended: Manage '\(classification.formulaToken)' with vfox",
                            table: "CoreViews"
                        )
                    )
                    .font(RackTypography.cardTitle)
                    .foregroundStyle(.primary)

                    Text(
                        String(
                            localized: "brew.guardrail.body",
                            defaultValue:
                                "Language runtimes installed via Homebrew can shadow vfox shims in PATH. Use vfox plugin '\(plugin)' for clean multi-version switching.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: RackSpacing.xs) {
                Button {
                    onJumpToVfox(plugin)
                } label: {
                    Label(
                        String(
                            localized: "brew.guardrail.jump_vfox",
                            defaultValue: "Open '\(plugin)' in SDKs · vfox",
                            table: "CoreViews"
                        ),
                        systemImage: "wrench.and.screwdriver"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .accessibilityIdentifier("cmdrack.brew.guardrailJumpVfox")
            }

            DisclosureGroup(
                isExpanded: $isEscapeExpanded,
                content: {
                    VStack(alignment: .leading, spacing: RackSpacing.xs) {
                        Text(
                            String(
                                localized: "brew.guardrail.escape_warning",
                                defaultValue:
                                    "Bypassing this guardrail installs a Homebrew Formula directly and may conflict with vfox PATH ordering.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        Button(
                            String(
                                localized: "brew.guardrail.bypass_install",
                                defaultValue: "Still Install '\(classification.formulaToken)' via Homebrew…",
                                table: "CoreViews"
                            ),
                            action: onBypassInstall
                        )
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(isBusy)
                        .accessibilityIdentifier("cmdrack.brew.guardrailBypassInstall")
                    }
                    .padding(.top, RackSpacing.xs)
                },
                label: {
                    Text(
                        String(
                            localized: "brew.guardrail.escape_toggle",
                            defaultValue: "Advanced Override: Install via Homebrew Instead",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .rackTouchHitTarget()
                }
            )
            .accessibilityIdentifier("cmdrack.brew.escapeToggle")
        }
        .padding(RackSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RackSemanticTone.warning.backgroundTint(contrast: colorSchemeContrast),
            in: RackRadius.rowShape
        )
        .overlay {
            RackRadius.rowShape.strokeBorder(
                RackSemanticTone.warning.borderColor(
                    contrast: colorSchemeContrast,
                    differentiateWithoutColor: differentiateWithoutColor
                ),
                lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cmdrack.brew.guardrailCard")
    }
}

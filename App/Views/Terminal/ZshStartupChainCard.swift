import RackCore
import SwiftUI

/// Section 1: Zsh startup-chain order diagnostics (`.zshenv -> .zprofile -> .zshrc`).
///
/// Uses CmdRack's strict 5-tone semantic palette (zero `.blue`/`.purple`), WCAG AA text contrast,
/// and stable composite identifiers (zero `id: \.offset`).
struct ZshStartupChainCard: View {
    let scan: ZshStartupChainScanResult
    @State private var isCompactPipeline = false

    private var hookReferenceItems: [HookReferenceItem] {
        var items: [HookReferenceItem] = []
        items.reserveCapacity(scan.brewShellenvLocations.count + scan.vfoxActivateLocations.count)
        for ref in scan.brewShellenvLocations {
            items.append(
                HookReferenceItem(
                    id: "brew|\(ref.filePath)|\(ref.fileRole.rawValue)|\(ref.lineNumber)|\(ref.lineContent)",
                    label: "brew shellenv",
                    reference: ref,
                    tone: ref.isConditionalGuard ? .success : .accent,
                    symbolName: ref.isConditionalGuard ? "checkmark.shield.fill" : "shippingbox"
                )
            )
        }
        for ref in scan.vfoxActivateLocations {
            items.append(
                HookReferenceItem(
                    id: "vfox|\(ref.filePath)|\(ref.fileRole.rawValue)|\(ref.lineNumber)|\(ref.lineContent)",
                    label: "vfox activate zsh",
                    reference: ref,
                    tone: .neutral,
                    symbolName: "wrench.and.screwdriver"
                )
            )
        }
        return items
    }

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "terminal.chain.title",
                defaultValue: "Zsh Startup Chain Diagnostics",
                table: "AuxViews"
            ),
            systemImage: "arrow.triangle.branch",
            trailing: {
                HStack(spacing: RackSpacing.xs) {
                    initOrderBadge
                    fenceStatusBadge
                }
            }
        ) {
            startupFilesPipeline

            HStack(alignment: .top, spacing: RackSpacing.xs) {
                Image(
                    systemName: scan.initOrderStatus == .optimal
                        ? "checkmark.circle.fill"
                        : "exclamationmark.triangle.fill"
                )
                .font(.callout)
                .foregroundStyle(
                    scan.initOrderStatus == .optimal
                        ? RackSemanticColor.success
                        : RackSemanticColor.warning
                )
                .accessibilityHidden(true)

                Text(initOrderExplanation(for: scan.initOrderStatus))
                    .font(RackTypography.bodySecondary)
                    .foregroundStyle(scan.initOrderStatus == .optimal ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !hookReferenceItems.isEmpty {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    ForEach(hookReferenceItems) { item in
                        lineReferenceRow(item)
                    }
                }
                .padding(RackSpacing.sm)
                .background(.quaternary.opacity(0.28), in: RackRadius.controlShape)
            }

            if !scan.conflicts.isEmpty {
                conflictsCard
            }

            if !scan.dynamicExportNames.isEmpty {
                let names = scan.dynamicExportNames.joined(separator: ", ")
                Label(
                    String(
                        localized: "terminal.chain.dynamic_exports",
                        defaultValue: "Dynamic export expressions detected (verify in Settings): \(names)",
                        table: "AuxViews"
                    ),
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 520
        } action: { compact in
            if isCompactPipeline != compact {
                isCompactPipeline = compact
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var startupFilesPipeline: some View {
        if isCompactPipeline {
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                ForEach(scan.files, id: \.role) { snapshot in
                    startupFileChip(snapshot: snapshot)
                }
            }
        } else {
            HStack(spacing: RackSpacing.xs) {
                ForEach(scan.files, id: \.role) { snapshot in
                    if snapshot.role != scan.files.first?.role {
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    startupFileChip(snapshot: snapshot)
                }
            }
        }
    }

    private func startupFileChip(snapshot: ZshStartupFileSnapshot) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            HStack(spacing: RackSpacing.xs) {
                Image(systemName: snapshot.exists ? "doc.text.fill" : "doc")
                    .font(.caption)
                    .foregroundStyle(snapshot.exists ? RackSemanticColor.accent : RackSemanticColor.neutral)
                    .accessibilityHidden(true)

                Text(snapshot.role.filename)
                    .font(.callout.monospaced().weight(.semibold))
                    .lineLimit(1)

                if snapshot.isSymlink {
                    RackStatusBadge(
                        String(localized: "terminal.chain.symlink_badge", defaultValue: "Symlink", table: "AuxViews"),
                        tone: .warning,
                        systemImage: "link"
                    )
                }
            }

            Text(
                snapshot.exists
                    ? String(
                        localized: "terminal.chain.lines_count",
                        defaultValue: "\(snapshot.lineCount) lines",
                        table: "AuxViews"
                    )
                    : String(localized: "terminal.chain.not_found", defaultValue: "Not present", table: "AuxViews")
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
    }

    private func lineReferenceRow(_ item: HookReferenceItem) -> some View {
        HStack(spacing: RackSpacing.xs) {
            RackStatusBadge(item.label, tone: item.tone, systemImage: item.symbolName)

            Text(verbatim: "\(item.reference.fileRole.filename):\(item.reference.lineNumber)")
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.primary)

            Text(item.reference.lineContent)
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)

            Spacer(minLength: 0)
        }
    }

    private var conflictsCard: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(spacing: RackSpacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(RackSemanticColor.warning)
                    .accessibilityHidden(true)
                Text(
                    String(
                        localized: "terminal.chain.conflicts_title",
                        defaultValue: "Conflicting Version Managers Detected (\(scan.conflicts.count))",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)
                .foregroundStyle(.primary)
            }

            ForEach(
                scan.conflicts,
                id: \.stableID
            ) { conflict in
                HStack(alignment: .top, spacing: RackSpacing.xs) {
                    RackStatusBadge(
                        conflict.manager,
                        tone: .warning,
                        systemImage: "exclamationmark.triangle"
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(conflict.fileRole.filename):\(conflict.lineNumber)")
                            .font(.caption.monospaced().weight(.medium))
                        Text(conflict.lineSnippet)
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(RackSpacing.sm)
        .background(RackSemanticColor.warning.opacity(0.10), in: RackRadius.controlShape)
    }

    private var initOrderBadge: some View {
        let isOK = (scan.initOrderStatus == .optimal)
        let title: String =
            switch scan.initOrderStatus {
            case .optimal:
                String(localized: "terminal.order.optimal", defaultValue: "Order Optimal", table: "AuxViews")
            case .outOfOrder:
                String(localized: "terminal.order.out_of_order", defaultValue: "Out of Order", table: "AuxViews")
            case .missingBrew:
                String(localized: "terminal.order.missing_brew", defaultValue: "Missing brew", table: "AuxViews")
            case .missingVfox:
                String(localized: "terminal.order.missing_vfox", defaultValue: "Missing vfox", table: "AuxViews")
            case .bothMissing:
                String(localized: "terminal.order.both_missing", defaultValue: "Not Initialized", table: "AuxViews")
            }

        return RackStatusBadge(
            title,
            tone: isOK ? .success : .warning,
            systemImage: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
    }

    private var fenceStatusBadge: some View {
        RackStatusBadge(
            scan.hasManagedFence
                ? String(localized: "terminal.fence.active", defaultValue: "Fence Active", table: "AuxViews")
                : String(localized: "terminal.fence.inactive", defaultValue: "Fence Not Installed", table: "AuxViews"),
            tone: scan.hasManagedFence ? .accent : .neutral,
            systemImage: scan.hasManagedFence ? "checkmark.shield.fill" : "shield.slash"
        )
    }

    private func initOrderExplanation(for status: ShellInitOrderStatus) -> String {
        switch status {
        case .optimal:
            String(
                localized: "terminal.order.desc.optimal",
                defaultValue:
                    "Homebrew shellenv runs before vfox activate zsh, keeping vfox SDK shims ahead on PATH.",
                table: "AuxViews"
            )
        case .outOfOrder:
            String(
                localized: "terminal.order.desc.out_of_order",
                defaultValue:
                    "brew shellenv appears after vfox activate zsh without a PATH guard and may shadow vfox language shims.",
                table: "AuxViews"
            )
        case .missingBrew:
            String(
                localized: "terminal.order.desc.missing_brew",
                defaultValue:
                    "No brew shellenv hook was found in your Zsh startup files. Apply the CmdRack fence to initialize Homebrew safely.",
                table: "AuxViews"
            )
        case .missingVfox:
            String(
                localized: "terminal.order.desc.missing_vfox",
                defaultValue:
                    "No vfox activate zsh hook was found in your Zsh startup files. Apply the CmdRack fence to activate vfox automatically.",
                table: "AuxViews"
            )
        case .bothMissing:
            String(
                localized: "terminal.order.desc.both_missing",
                defaultValue:
                    "Neither brew shellenv nor vfox activate zsh was found. Apply the 4-line CmdRack fence to source ~/.config/cmdrack/shell.zsh safely.",
                table: "AuxViews"
            )
        }
    }
}

private struct HookReferenceItem: Identifiable {
    let id: String
    let label: String
    let reference: ShellLineReference
    let tone: RackSemanticTone
    let symbolName: String
}

private extension ShellVersionManagerConflict {
    var stableID: String {
        "\(manager)|\(filePath)|\(fileRole.rawValue)|\(lineNumber)|\(lineSnippet)"
    }
}

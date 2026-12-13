import AppKit
import RackCore
import SwiftUI

struct QuickLauncherPanelView: View {
    @Bindable var controller: QuickLauncherPanelController
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            Divider()
            resultsBody
            Divider()
            footerBar
        }
        .frame(width: 620, height: 440)
        .background {
            if reduceTransparency {
                RackRadius.panelShape
                    .fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .containerShape(.rect(cornerRadius: RackRadius.panel, style: .continuous))
        .clipShape(RackRadius.panelShape)
        .overlay {
            if reduceTransparency || colorSchemeContrast == .increased {
                RackRadius.panelShape
                    .strokeBorder(
                        RackSurface.chromeBorder(contrast: colorSchemeContrast),
                        lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                    )
            }
        }
        .onAppear {
            isSearchFocused = true
        }
        .onChange(of: controller.focusRequestToken) { _, _ in
            isSearchFocused = true
        }
        .onKeyPress(.upArrow) {
            controller.moveSelectionUp()
            return .handled
        }
        .onKeyPress(.downArrow) {
            controller.moveSelectionDown()
            return .handled
        }
        .onKeyPress(.return) {
            controller.launchSelected()
            return .handled
        }
        .onKeyPress(.escape) {
            controller.hide()
            return .handled
        }
    }

    // MARK: - Search Header

    private var searchHeader: some View {
        HStack(spacing: RackSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(
                String(
                    localized: "quicklauncher.search.placeholder",
                    defaultValue: "Search installed apps or short aliases…"
                ),
                text: $controller.query
            )
            .textFieldStyle(.plain)
            .font(.title3)
            .focused($isSearchFocused)
            .onSubmit {
                controller.launchSelected()
            }
            .accessibilityIdentifier("cmdrack.quicklaunch.panelInput")

            if !controller.query.isEmpty {
                Button {
                    controller.query = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .rackTouchHitTarget()
                }
                .buttonStyle(RackPlainPressButtonStyle())
                .accessibilityLabel(
                    String(localized: "quicklauncher.clear_search", defaultValue: "Clear search")
                )
            }

            Button {
                controller.hide()
            } label: {
                RackKeycap(String(localized: "quicklauncher.esc_badge", defaultValue: "ESC"))
                    .rackTouchHitTarget()
            }
            .buttonStyle(RackPlainPressButtonStyle())
            .accessibilityLabel(String(localized: "common.close", defaultValue: "Close"))
        }
        .padding(.horizontal, RackSpacing.md)
        .padding(.vertical, RackSpacing.xs)
    }

    // MARK: - Dense Results List (No Liquid Glass on content rows)

    private var resultsBody: some View {
        Group {
            if controller.results.isEmpty {
                RackEmptyStateView(
                    title: String(localized: "quicklauncher.empty.title", defaultValue: "No Matching Applications"),
                    systemImage: "app.dashed",
                    description: String(
                        localized: "quicklauncher.empty.description",
                        defaultValue: "Try a different app name or add a short alias in Quick Launch."
                    )
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(controller.results.enumerated()), id: \.element.id) { index, item in
                                QuickLauncherResultRow(
                                    item: item,
                                    icon: controller.icon(for: item.app.path),
                                    isSelected: index == controller.selectedIndex
                                ) {
                                    controller.selectedIndex = index
                                    controller.launch(item: item)
                                }
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, RackSpacing.xs)
                        .padding(.vertical, RackSpacing.xs)
                    }
                    .onChange(of: controller.selectedIndex) { _, _ in
                        guard let targetID = controller.selectedItemID else { return }
                        if reduceMotion {
                            proxy.scrollTo(targetID, anchor: .center)
                        } else {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(targetID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer Hints (Concentric Bottom Edge + RackKeycap)

    private var footerBar: some View {
        HStack(spacing: RackSpacing.sm) {
            Label(
                String(localized: "quicklauncher.footer.title", defaultValue: "CmdRack Quick Launch"),
                systemImage: "bolt.circle.fill"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            Spacer(minLength: RackSpacing.xs)

            HStack(spacing: RackSpacing.sm) {
                keyHint(
                    keys: "↑↓",
                    label: String(localized: "quicklauncher.hint.navigate", defaultValue: "Navigate")
                )
                keyHint(
                    keys: "↩",
                    label: String(localized: "quicklauncher.hint.launch", defaultValue: "Launch")
                )
                keyHint(
                    keys: "⎋",
                    label: String(localized: "quicklauncher.hint.close", defaultValue: "Close")
                )
            }
        }
        .padding(.horizontal, RackSpacing.md)
        .padding(.vertical, RackSpacing.xs)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(reduceTransparency ? 0.9 : 0.28),
            in: ConcentricRectangle(uniformTopCorners: .fixed(0), uniformBottomCorners: .concentric)
        )
    }

    private func keyHint(keys: String, label: String) -> some View {
        HStack(spacing: RackSpacing.xxs) {
            RackKeycap(keys)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct QuickLauncherResultRow: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let item: QuickLaunchSearchItem
    let icon: NSImage
    let isSelected: Bool
    let onLaunch: () -> Void

    var body: some View {
        let selectionShape = ConcentricRectangle(
            corners: .concentric(minimum: .fixed(RackRadius.row)),
            isUniform: true
        )

        Button(action: onLaunch) {
            HStack(spacing: RackSpacing.sm) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: RackSpacing.xs) {
                        Text(item.app.name)
                            .font(RackTypography.rowTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if item.matchTier == .exactAlias {
                            Text(String(localized: "quicklauncher.badge.exact", defaultValue: "Exact"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RackSemanticColor.accent, in: Capsule())
                        }
                    }

                    Text(item.app.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: RackSpacing.xs)

                if let primaryAlias = item.matchedAlias ?? item.aliases.first {
                    Text(primaryAlias.alias)
                        .font(.callout.monospaced().weight(.semibold))
                        .foregroundStyle(isSelected ? RackSemanticColor.accent : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, RackSpacing.xxs)
                        .background(
                            isSelected
                                ? RackSemanticColor.accent.opacity(colorSchemeContrast == .increased ? 0.24 : 0.16)
                                : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, RackSpacing.sm)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(
                isSelected
                    ? RackSemanticColor.accent.opacity(colorSchemeContrast == .increased ? 0.22 : 0.14)
                    : Color.clear,
                in: selectionShape
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(RackPlainPressButtonStyle())
    }
}

#Preview("Quick Launcher Panel — Light") {
    QuickLauncherPanelView(controller: QuickLauncherPanelController.previewController())
        .padding()
        .preferredColorScheme(.light)
}

#Preview("Quick Launcher Panel — Dark") {
    QuickLauncherPanelView(controller: QuickLauncherPanelController.previewController())
        .padding()
        .preferredColorScheme(.dark)
}

import AppKit
import RackCore
import SwiftUI

struct QuickLauncherPanelView: View {
    @Bindable var controller: QuickLauncherPanelController
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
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
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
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
        HStack(spacing: 10) {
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
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    String(localized: "quicklauncher.clear_search", defaultValue: "Clear search")
                )
            }

            Button {
                controller.hide()
            } label: {
                Text(String(localized: "quicklauncher.esc_badge", defaultValue: "ESC"))
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "common.close", defaultValue: "Close"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Dense Results List (No Liquid Glass on content rows)

    private var resultsBody: some View {
        Group {
            if controller.results.isEmpty {
                ContentUnavailableView(
                    String(localized: "quicklauncher.empty.title", defaultValue: "No Matching Applications"),
                    systemImage: "app.dashed",
                    description: Text(
                        String(
                            localized: "quicklauncher.empty.description",
                            defaultValue: "Try a different app name or add a short alias in Quick Launch."
                        )
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: controller.selectedIndex) { _, newIndex in
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer Hints

    private var footerBar: some View {
        HStack(spacing: 14) {
            Label(
                String(localized: "quicklauncher.footer.title", defaultValue: "CmdRack Quick Launch"),
                systemImage: "bolt.circle.fill"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            Spacer()

            Text(
                String(
                    localized: "quicklauncher.footer.hints",
                    defaultValue: "↑↓ Navigate · ↩ Launch · ⎋ Close"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct QuickLauncherResultRow: View {
    let item: QuickLaunchSearchItem
    let icon: NSImage
    let isSelected: Bool
    let onLaunch: () -> Void

    var body: some View {
        Button(action: onLaunch) {
            HStack(spacing: 12) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.app.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if item.matchTier == .exactAlias {
                            Text(String(localized: "quicklauncher.badge.exact", defaultValue: "Exact"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor, in: Capsule())
                        }
                    }

                    Text(item.app.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if let primaryAlias = item.matchedAlias ?? item.aliases.first {
                    Text(primaryAlias.alias)
                        .font(.callout.monospaced().weight(.semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    QuickLauncherPanelView(controller: QuickLauncherPanelController.previewController())
        .padding()
}

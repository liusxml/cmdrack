import RackCore
import SwiftUI

/// Section 2: Read-only `.zshrc` and managed `shell.zsh` preview card.
///
/// Uses `ViewThatFits` so the tab picker and utility actions adapt cleanly on `920 pt` windows,
/// and renders a horizontal-only `RackCodeContainer` with an expand toggle so the outer page
/// `ScrollView` never hits nested vertical scroll hijacking.
struct ShellConfigPreviewCard: View {
    private static let collapsedLineLimit = 14

    @Bindable var store: TerminalStore
    @State private var isExpanded = false
    @State private var isCompactLayout = false

    private var fullPreviewText: String {
        switch store.selectedPreviewTab {
        case .zshrc:
            store.scanResult?.targetZshrcPreview ?? ""
        case .managedShell:
            store.managedShellPreview
        }
    }

    private var currentPath: String {
        store.selectedPreviewTab == .zshrc ? store.targetZshrcPath : store.managedShellPath
    }

    private var previewLines: [Substring] {
        fullPreviewText.split(separator: "\n", omittingEmptySubsequences: false)
    }

    private var hasCollapsedOverflow: Bool {
        previewLines.count > Self.collapsedLineLimit
    }

    private var displayedPreviewText: String {
        guard !isExpanded, hasCollapsedOverflow else {
            return fullPreviewText
        }
        return previewLines.prefix(Self.collapsedLineLimit).joined(separator: "\n")
    }

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "terminal.preview.title",
                defaultValue: "Read-Only Shell Preview",
                table: "AuxViews"
            ),
            systemImage: "doc.plaintext",
            trailing: {
                HStack(spacing: RackSpacing.xs) {
                    Button {
                        store.copyCurrentPreviewContent()
                    } label: {
                        Label(
                            String(localized: "aux.common.copy", defaultValue: "Copy", table: "AuxViews"),
                            systemImage: "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        store.revealInFinder(path: currentPath)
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
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        ) {
            if isCompactLayout {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    fileTabPicker
                    pathAndPendingStrip
                }
            } else {
                HStack(spacing: RackSpacing.sm) {
                    fileTabPicker
                    pathAndPendingStrip
                    Spacer(minLength: 0)
                }
            }

            RackCodeContainer(
                text: displayedPreviewText,
                emptyPlaceholder: String(
                    localized: "terminal.preview.empty",
                    defaultValue: "(File does not exist or is currently empty.)",
                    table: "AuxViews"
                ),
                axes: [.horizontal]
            )

            if hasCollapsedOverflow {
                HStack {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        Label(
                            isExpanded
                                ? String(
                                    localized: "terminal.preview.collapse",
                                    defaultValue: "Show Fewer Lines",
                                    table: "AuxViews"
                                )
                                : String(
                                    localized: "terminal.preview.show_all",
                                    defaultValue: "Show All (\(previewLines.count) lines)",
                                    table: "AuxViews"
                                ),
                            systemImage: isExpanded ? "chevron.up" : "chevron.down"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()
                }
            }
        }
        .onChange(of: store.selectedPreviewTab) { _, _ in
            isExpanded = false
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 560
        } action: { compact in
            if isCompactLayout != compact {
                isCompactLayout = compact
            }
        }
    }

    private var fileTabPicker: some View {
        Picker(
            String(localized: "terminal.preview.picker", defaultValue: "Preview File", table: "AuxViews"),
            selection: $store.selectedPreviewTab
        ) {
            ForEach(TerminalPreviewTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("cmdrack.terminal.preview")
    }

    private var pathAndPendingStrip: some View {
        HStack(spacing: RackSpacing.xs) {
            Text(currentPath)
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if store.selectedPreviewTab == .managedShell && store.managedShellHasPendingChanges {
                RackStatusBadge(
                    String(
                        localized: "terminal.preview.pending_sync",
                        defaultValue: "Pending Sync",
                        table: "AuxViews"
                    ),
                    tone: .warning,
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
        }
    }
}

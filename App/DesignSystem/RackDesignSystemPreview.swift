#if DEBUG
    import SwiftUI

    private enum PreviewScopeItem: String, CaseIterable, Identifiable {
        case all = "All"
        case formula = "Formula"
        case cask = "Cask"
        case installed = "Installed"
        case outdated = "Outdated"

        var id: String { rawValue }
    }

    private struct RackDesignSystemGalleryView: View {
        @State private var selectedScope: PreviewScopeItem = .outdated

        private let sampleDiffLines = RackDiffLine.parse(
            """
            --- a/.zshrc
            +++ b/.zshrc
            @@ -12,2 +12,4 @@
             export EDITOR='code --wait'
            -eval "$(brew shellenv)"
            +# >>> CmdRack managed block >>>
            +[[ -f "$HOME/.config/cmdrack/shell.zsh" ]] && source "$HOME/.config/cmdrack/shell.zsh"
            +# <<< CmdRack managed block <<<
            """
        )

        var body: some View {
            VStack(spacing: 0) {
                RackInlineBanner(
                    severity: .warning,
                    style: .topStrip,
                    message: "Offline mode — cached Homebrew catalog and local vfox SDKs remain available.",
                    actionTitle: "Retry",
                    onAction: {},
                    onDismiss: {}
                )

                RackScopeBar(
                    items: PreviewScopeItem.allCases,
                    selection: $selectedScope,
                    title: \.rawValue,
                    count: { item in
                        switch item {
                        case .installed: 48
                        case .outdated: 3
                        default: nil
                        }
                    },
                    trailing: {
                        Text("48 installed")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                )

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: RackSpacing.lg) {
                        badgesAndKeycapsCard
                        bannersAndChromeCard
                        diffAndCodeCard
                        statesAndSheetCard
                    }
                    .padding(RackSpacing.lg)
                }
            }
            .frame(width: 920, height: 940)
        }

        private var badgesAndKeycapsCard: some View {
            RackSectionCard(
                title: "Status Badges, Keycaps & Interactive Card",
                systemImage: "checkmark.seal",
                subtitle: "Strict 5-tone semantic palette with icon + text double coding.",
                trailing: {
                    HStack(spacing: RackSpacing.xs) {
                        RackKeycap("⌘F")
                        RackKeycap("⇧⌘T")
                        RackKeycap("↩")
                    }
                }
            ) {
                HStack(spacing: RackSpacing.xs) {
                    RackStatusBadge("Ready", tone: .success)
                    RackStatusBadge("3 Outdated", tone: .warning, systemImage: "arrow.up.circle.fill")
                    RackStatusBadge("High CVE", tone: .destructive)
                    RackStatusBadge("Active", tone: .accent, systemImage: "sparkles")
                    RackStatusBadge("Formula", tone: .neutral, systemImage: "shippingbox")
                }

                HStack(spacing: RackSpacing.sm) {
                    PreviewStatTile(title: "Homebrew", value: "7.0.21")
                    PreviewStatTile(title: "vfox", value: "1.1.1")
                }
            }
        }

        private var bannersAndChromeCard: some View {
            RackSectionCard(
                title: "Inset Banners & L3 Chrome Surface",
                systemImage: "sparkles.rectangle.stack"
            ) {
                RackInlineBanner(
                    severity: .info,
                    style: .insetCard,
                    title: "Managed by vfox",
                    message:
                        "Language SDK runtimes such as Node.js and Python are managed by vfox rather than Homebrew.",
                    actionTitle: "Open in vfox",
                    actionProminent: true,
                    onAction: {}
                )

                RackInlineBanner(
                    severity: .success,
                    style: .insetCard,
                    message: "Synced ~/.config/cmdrack/shell.zsh after /bin/zsh -n passed.",
                    onDismiss: {}
                )

                GlassEffectContainer(spacing: RackSpacing.xs) {
                    HStack(spacing: RackSpacing.xs) {
                        Button("Floating Pill") {}
                            .buttonStyle(.glass)
                            .controlSize(.regular)

                        Button("Primary Glass") {}
                            .buttonStyle(.glassProminent)
                            .controlSize(.regular)

                        HStack(spacing: RackSpacing.xxs) {
                            Image(systemName: "bolt.circle.fill")
                                .foregroundStyle(RackSemanticColor.accent)
                            Text("Custom L3 Chrome Pill")
                                .font(.callout.weight(.medium))
                        }
                        .padding(.horizontal, RackSpacing.sm)
                        .padding(.vertical, 6)
                        .rackChromeSurface(in: Capsule(), interactive: false)
                    }
                }
            }
        }

        private var diffAndCodeCard: some View {
            RackSectionCard(
                title: "L2 Opaque Code & Unified Diff Container",
                systemImage: "doc.text.magnifyingglass"
            ) {
                RackCodeContainer(minHeight: 96, maxHeight: 140) {
                    RackUnifiedDiffView(lines: sampleDiffLines)
                }
            }
        }

        private var statesAndSheetCard: some View {
            HStack(alignment: .top, spacing: RackSpacing.md) {
                RackSectionCard(title: "Empty State", systemImage: "tray") {
                    RackEmptyStateView(
                        title: "No Matching Packages",
                        systemImage: "magnifyingglass",
                        description: "Try a different keyword or clear the active scope filter.",
                        actionTitle: "Clear Filter",
                        onAction: {}
                    )
                    .frame(height: 180)
                }

                RackSectionCard(title: "Loading State", systemImage: "hourglass") {
                    RackLoadingStateView("Loading Homebrew catalog and installed inventory…")
                        .frame(height: 180)
                }
            }
        }
    }

    private struct PreviewStatTile: View {
        let title: String
        let value: String

        var body: some View {
            Button(action: {}) {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    Text(title)
                        .font(RackTypography.cardTitle)
                    Text(value)
                        .font(RackTypography.kpiNumber)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(RackSpacing.sm)
            }
            .buttonStyle(RackInteractiveCardButtonStyle())
        }
    }

    private struct RackSheetScaffoldPreviewView: View {
        var body: some View {
            RackSheetScaffold(
                title: "Review Homebrew Upgrade",
                subtitle: "brew upgrade --dry-run ripgrep",
                isMonospacedSubtitle: true,
                systemImage: "arrow.up.circle.fill",
                tone: .accent,
                sizing: RackSheetSizing(minWidth: 520, idealWidth: 560, minHeight: 300),
                cancel: RackSheetCancelAction(action: {}),
                primary: RackSheetPrimaryAction("Upgrade", action: {})
            ) {
                VStack(alignment: .leading, spacing: RackSpacing.sm) {
                    RackInlineBanner(
                        severity: .info,
                        style: .insetCard,
                        message: "Dry-run verified: 1 formula will be upgraded with no elevated permissions required."
                    )

                    RackCodeContainer(
                        text: "==> Upgrading 1 outdated package:\nripgrep 14.1.0 -> 14.1.1",
                        minHeight: 72,
                        maxHeight: 120
                    )
                }
            }
            .headerTrailing {
                RackStatusBadge("Dry-Run Verified", tone: .success)
            }
        }
    }

    #Preview("Design System Gallery — Light") {
        RackDesignSystemGalleryView()
            .preferredColorScheme(.light)
    }

    #Preview("Design System Gallery — Dark") {
        RackDesignSystemGalleryView()
            .preferredColorScheme(.dark)
    }

    #Preview("Sheet Scaffold — Light") {
        RackSheetScaffoldPreviewView()
            .preferredColorScheme(.light)
    }

    #Preview("Sheet Scaffold — Dark") {
        RackSheetScaffoldPreviewView()
            .preferredColorScheme(.dark)
    }
#endif

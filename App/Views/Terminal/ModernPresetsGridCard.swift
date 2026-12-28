import RackCore
import SwiftUI

/// Section 4: Modern Terminal & CLI Presets grid (100% delegated to `BrewService`).
///
/// Downgrades all 12 preset action buttons from `.borderedProminent` to `.bordered` (or a double-coded
/// `Installed` badge + `…` menu for installed tools) so the Window Toolbar retains the single primary CTA.
struct ModernPresetsGridCard: View {
    @Bindable var store: TerminalStore
    let isAppWriteTaskActive: Bool
    @State private var columnCount = 2

    private var presetRows: [[ShellToolPreset]] {
        let count = max(1, columnCount)
        return stride(from: 0, to: store.presets.count, by: count).map { start in
            Array(store.presets[start..<min(start + count, store.presets.count)])
        }
    }

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "terminal.presets.title",
                defaultValue: "Modern Terminal & CLI Presets",
                table: "AuxViews"
            ),
            systemImage: "shippingbox.fill",
            subtitle: String(
                localized: "terminal.presets.delegated_note",
                defaultValue: "Installed via Homebrew (--dry-run preview + PTY)",
                table: "AuxViews"
            )
        ) {
            Grid(horizontalSpacing: RackSpacing.sm, verticalSpacing: RackSpacing.sm) {
                ForEach(presetRows, id: \.first?.id) { row in
                    GridRow {
                        ForEach(row) { preset in
                            presetCard(for: preset)
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: Int.self) { proxy in
            proxy.size.width >= 820 ? 3 : 2
        } action: { newColumns in
            if columnCount != newColumns {
                columnCount = newColumns
            }
        }
    }

    private func presetCard(for preset: ShellToolPreset) -> some View {
        TerminalPresetCard(
            preset: preset,
            summary: Self.localizedPresetSummary(for: preset),
            isInstalled: store.isPresetInstalled(preset),
            isInitEnabled: store.isPresetShellInitEnabled(preset),
            isPlanning: store.planningPresetID == preset.id,
            isActionDisabled: store.planningPresetID != nil || store.isInstallingPreset
                || isAppWriteTaskActive,
            isToggleDisabled: store.isSavingShell,
            starshipStyle: preset.id == "starship" ? $store.starshipStyle : nil,
            onInstallOrRecheck: {
                Task { await store.preparePresetInstall(for: preset) }
            },
            onToggleInit: { enabled in
                await store.togglePresetInitEntry(for: preset, enabled: enabled)
            },
            onCopyBrewCommand: {
                let command =
                    preset.packageKind == .cask
                    ? "brew install --cask \(preset.brewToken)"
                    : "brew install \(preset.brewToken)"
                RackPasteboard.copy(command)
            }
        )
    }

    private static func localizedPresetSummary(for preset: ShellToolPreset) -> String {
        switch preset.id {
        case "ghostty":
            String(
                localized: "terminal.preset.ghostty.summary",
                defaultValue: "Fast, native, GPU-accelerated terminal emulator.",
                table: "AuxViews"
            )
        case "iterm2":
            String(
                localized: "terminal.preset.iterm2.summary",
                defaultValue: "Feature-rich macOS terminal emulator.",
                table: "AuxViews"
            )
        case "starship":
            String(
                localized: "terminal.preset.starship.summary",
                defaultValue: "Cross-shell customizable prompt with Nerd Font or plain-text preset.",
                table: "AuxViews"
            )
        case "zoxide":
            String(
                localized: "terminal.preset.zoxide.summary",
                defaultValue: "Smarter cd command inspired by z and autojump.",
                table: "AuxViews"
            )
        case "fzf":
            String(
                localized: "terminal.preset.fzf.summary",
                defaultValue: "Command-line fuzzy finder with Zsh keybindings.",
                table: "AuxViews"
            )
        case "atuin":
            String(
                localized: "terminal.preset.atuin.summary",
                defaultValue: "Shell history search backed by local SQLite.",
                table: "AuxViews"
            )
        case "direnv":
            String(
                localized: "terminal.preset.direnv.summary",
                defaultValue: "Automatic per-directory environment loading.",
                table: "AuxViews"
            )
        case "eza":
            String(
                localized: "terminal.preset.eza.summary",
                defaultValue: "Modern replacement for ls with Git status support.",
                table: "AuxViews"
            )
        case "bat":
            String(
                localized: "terminal.preset.bat.summary",
                defaultValue: "Cat clone with syntax highlighting and Git integration.",
                table: "AuxViews"
            )
        case "ripgrep":
            String(
                localized: "terminal.preset.ripgrep.summary",
                defaultValue: "Ultra-fast recursive line-oriented search tool (rg).",
                table: "AuxViews"
            )
        case "fd":
            String(
                localized: "terminal.preset.fd.summary",
                defaultValue: "Simple, fast, and user-friendly alternative to find.",
                table: "AuxViews"
            )
        case "jq":
            String(
                localized: "terminal.preset.jq.summary",
                defaultValue: "Lightweight and flexible command-line JSON processor.",
                table: "AuxViews"
            )
        default:
            preset.summary
        }
    }
}

private struct TerminalPresetCard: View {
    let preset: ShellToolPreset
    let summary: String
    let isInstalled: Bool
    let isInitEnabled: Bool
    let isPlanning: Bool
    let isActionDisabled: Bool
    let isToggleDisabled: Bool
    let starshipStyle: Binding<StarshipPromptStyle>?
    let onInstallOrRecheck: () -> Void
    let onToggleInit: @MainActor (Bool) async -> Void
    let onCopyBrewCommand: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            HStack(alignment: .top, spacing: RackSpacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: RackSpacing.xs) {
                        Text(preset.displayName)
                            .font(RackTypography.cardTitle)
                            .lineLimit(1)

                        Text(verbatim: preset.packageKind == .cask ? "Cask" : "Formula")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.65), in: Capsule())
                    }

                    Text(preset.brewToken)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: RackSpacing.xs)

                if isInstalled {
                    RackStatusBadge(
                        String(localized: "terminal.presets.installed", defaultValue: "Installed", table: "AuxViews"),
                        tone: .success,
                        systemImage: "checkmark.circle.fill"
                    )
                }
            }

            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let starshipStyle {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    Text(
                        String(
                            localized: "terminal.starship.prompt_style",
                            defaultValue: "Prompt Glyph Mode",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                    Picker(
                        String(
                            localized: "terminal.starship.prompt_style",
                            defaultValue: "Prompt Glyph Mode",
                            table: "AuxViews"
                        ),
                        selection: starshipStyle
                    ) {
                        ForEach(StarshipPromptStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            Spacer(minLength: 2)

            HStack(spacing: RackSpacing.xs) {
                if isInstalled {
                    Menu {
                        presetMenuActions
                    } label: {
                        HStack(spacing: RackSpacing.xxs) {
                            if isPlanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "ellipsis.circle")
                                    .foregroundStyle(.secondary)
                            }
                            Text(
                                String(
                                    localized: "terminal.presets.manage",
                                    defaultValue: "Manage",
                                    table: "AuxViews"
                                )
                            )
                            .font(.callout)
                        }
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                } else {
                    Button(action: onInstallOrRecheck) {
                        HStack(spacing: RackSpacing.xxs) {
                            if isPlanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.circle")
                            }
                            Text(
                                String(
                                    localized: "terminal.presets.install",
                                    defaultValue: "Install via Homebrew",
                                    table: "AuxViews"
                                )
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(isActionDisabled)
                }

                if preset.shellInitSnippet != nil {
                    Spacer(minLength: RackSpacing.xs)
                    RackAsyncToggle(
                        String(localized: "terminal.presets.zsh_init", defaultValue: "Zsh Init", table: "AuxViews"),
                        isOn: isInitEnabled,
                        isDisabled: isToggleDisabled,
                        onToggle: onToggleInit
                    )
                }
            }
        }
        .padding(RackSpacing.sm)
        .frame(maxWidth: .infinity, minHeight: 142, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.rowShape)
        .contextMenu {
            presetMenuActions
        }
    }

    @ViewBuilder
    private var presetMenuActions: some View {
        Button(action: onInstallOrRecheck) {
            Label(
                isInstalled
                    ? String(
                        localized: "terminal.presets.reinstall",
                        defaultValue: "Re-check / Install",
                        table: "AuxViews"
                    )
                    : String(
                        localized: "terminal.presets.install",
                        defaultValue: "Install via Homebrew",
                        table: "AuxViews"
                    ),
                systemImage: isInstalled ? "arrow.clockwise" : "arrow.down.circle"
            )
        }
        .disabled(isActionDisabled)

        if preset.shellInitSnippet != nil {
            Button {
                Task { await onToggleInit(!isInitEnabled) }
            } label: {
                Label(
                    isInitEnabled
                        ? String(
                            localized: "terminal.presets.disable_init",
                            defaultValue: "Disable Zsh Init",
                            table: "AuxViews"
                        )
                        : String(
                            localized: "terminal.presets.enable_init",
                            defaultValue: "Enable Zsh Init",
                            table: "AuxViews"
                        ),
                    systemImage: "terminal"
                )
            }
            .disabled(isToggleDisabled)
        }

        Button(action: onCopyBrewCommand) {
            Label(
                String(
                    localized: "terminal.presets.copy_brew_cmd", defaultValue: "Copy CLI Command", table: "AuxViews"),
                systemImage: "doc.on.doc"
            )
        }
    }
}

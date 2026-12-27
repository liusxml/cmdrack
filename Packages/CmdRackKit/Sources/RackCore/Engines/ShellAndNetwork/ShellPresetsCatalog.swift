import Foundation

extension ShellConfigStore {
    /// Built-in modern terminal and CLI tool preset catalog aligned with the CmdRack design specification.
    public static let builtInPresets: [ShellToolPreset] = [
        ShellToolPreset(
            id: "ghostty",
            displayName: "Ghostty",
            summary: "Fast, native, GPU-accelerated terminal emulator.",
            packageKind: .cask,
            brewToken: "ghostty"
        ),
        ShellToolPreset(
            id: "iterm2",
            displayName: "iTerm2",
            summary: "Feature-rich macOS terminal emulator.",
            packageKind: .cask,
            brewToken: "iterm2"
        ),
        ShellToolPreset(
            id: "starship",
            displayName: "Starship",
            summary: "Cross-shell customizable prompt.",
            packageKind: .formula,
            brewToken: "starship",
            companionCaskToken: "font-jetbrains-mono-nerd-font",
            shellInitSnippet: #"(( $+commands[starship] )) && eval "$(starship init zsh)""#
        ),
        ShellToolPreset(
            id: "zoxide",
            displayName: "zoxide",
            summary: "Smarter cd command inspired by z and autojump.",
            packageKind: .formula,
            brewToken: "zoxide",
            shellInitSnippet: #"(( $+commands[zoxide] )) && eval "$(zoxide init zsh)""#
        ),
        ShellToolPreset(
            id: "fzf",
            displayName: "fzf",
            summary: "Command-line fuzzy finder with Zsh keybindings.",
            packageKind: .formula,
            brewToken: "fzf",
            shellInitSnippet: #"(( $+commands[fzf] )) && source <(fzf --zsh)"#
        ),
        ShellToolPreset(
            id: "atuin",
            displayName: "Atuin",
            summary: "Magical shell history with SQLite search.",
            packageKind: .formula,
            brewToken: "atuin",
            shellInitSnippet: #"(( $+commands[atuin] )) && eval "$(atuin init zsh)""#
        ),
        ShellToolPreset(
            id: "direnv",
            displayName: "direnv",
            summary: "Unclutter your .profile with per-directory environments.",
            packageKind: .formula,
            brewToken: "direnv",
            shellInitSnippet: #"(( $+commands[direnv] )) && eval "$(direnv hook zsh)""#
        ),
        ShellToolPreset(
            id: "eza",
            displayName: "eza",
            summary: "Modern replacement for ls with Git status support.",
            packageKind: .formula,
            brewToken: "eza",
            shellInitSnippet: #"(( $+commands[eza] )) && alias ll='eza -la --git'"#
        ),
        ShellToolPreset(
            id: "bat",
            displayName: "bat",
            summary: "Cat clone with syntax highlighting and Git integration.",
            packageKind: .formula,
            brewToken: "bat",
            shellInitSnippet: #"(( $+commands[bat] )) && export BAT_PAGING='auto'"#
        ),
        ShellToolPreset(
            id: "ripgrep",
            displayName: "ripgrep",
            summary: "Ultra-fast recursive line-oriented search tool (rg).",
            packageKind: .formula,
            brewToken: "ripgrep"
        ),
        ShellToolPreset(
            id: "fd",
            displayName: "fd",
            summary: "Simple, fast, and user-friendly alternative to find.",
            packageKind: .formula,
            brewToken: "fd"
        ),
        ShellToolPreset(
            id: "jq",
            displayName: "jq",
            summary: "Lightweight and flexible command-line JSON processor.",
            packageKind: .formula,
            brewToken: "jq"
        ),
    ]

    // MARK: - 5. Modern CLI Tool Preset Catalog & Installation Delegation

    public static func preset(id: String) -> ShellToolPreset? {
        builtInPresets.first { $0.id == id }
    }

    /// Delegates installation of a built-in terminal/CLI preset (and optional companion Nerd Font cask)
    /// to `PresetPackageInstalling` (`BrewService` in PR 2.2), optionally persisting its shell init entry.
    @discardableResult
    public func installPreset(
        id presetID: String,
        includeCompanionCask: Bool = false,
        registerShellInitEntry: Bool = true,
        using installer: any PresetPackageInstalling
    ) async throws(RackError) -> ShellToolPreset {
        guard let preset = Self.preset(id: presetID) else {
            throw .commandFailed(
                command: "preset:\(presetID)",
                exitCode: 2,
                stderrSummary: "Unknown shell tool preset '\(presetID)'."
            )
        }

        if registerShellInitEntry && preset.shellInitSnippet != nil && stateStore == nil {
            throw .databaseError(
                detail: "ShellConfigStore requires a StateStore to register shell init entry for preset '\(preset.id)'."
            )
        }

        try await installer.installPresetPackage(token: preset.brewToken, kind: preset.packageKind)

        if includeCompanionCask, let companion = preset.companionCaskToken {
            try await installer.installPresetPackage(token: companion, kind: .cask)
        }

        if registerShellInitEntry, let snippet = preset.shellInitSnippet, let stateStore {
            let entry = ShellEntry(
                id: "preset:\(preset.id)",
                kind: .presetInit,
                name: preset.id,
                value: snippet,
                presetID: preset.id,
                enabled: true,
                sortOrder: Self.builtInPresets.firstIndex(where: { $0.id == preset.id }) ?? 0
            )
            try stateStore.upsertShellEntry(entry)
        }

        return preset
    }

    internal static func resolvePresetInitSnippet(for entry: ShellEntry) -> String {
        let trimmedValue = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedValue.isEmpty {
            return trimmedValue
        }
        if let presetID = entry.presetID, let preset = preset(id: presetID), let snippet = preset.shellInitSnippet {
            return snippet
        }
        return ""
    }

}

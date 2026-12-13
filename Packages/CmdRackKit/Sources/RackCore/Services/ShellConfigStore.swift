public import Foundation
import Synchronization

// MARK: - Preset Package Installation Dependency Inversion

/// Headless protocol delegating preset CLI/terminal package installation to `BrewService`
/// without creating compile-time coupling between `ShellConfigStore` and `BrewService`.
public protocol PresetPackageInstalling: Sendable {
    func installPresetPackage(token: String, kind: PackageKind) async throws(RackError)
}

// MARK: - Shell Startup Chain & Diagnostic Models

public enum ZshStartupFileRole: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case zshenv
    case zprofile
    case zshrc

    public var chainOrder: Int {
        switch self {
        case .zshenv:
            0
        case .zprofile:
            1
        case .zshrc:
            2
        }
    }

    public var filename: String {
        ".\(rawValue)"
    }

    public static func < (lhs: ZshStartupFileRole, rhs: ZshStartupFileRole) -> Bool {
        lhs.chainOrder < rhs.chainOrder
    }
}

public struct ShellLineReference: Codable, Sendable, Equatable, Comparable {
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int
    public let lineContent: String
    public let isConditionalGuard: Bool

    public init(
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int,
        lineContent: String,
        isConditionalGuard: Bool = false
    ) {
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
        self.lineContent = lineContent
        self.isConditionalGuard = isConditionalGuard
    }

    public static func < (lhs: ShellLineReference, rhs: ShellLineReference) -> Bool {
        if lhs.fileRole != rhs.fileRole {
            return lhs.fileRole < rhs.fileRole
        }
        return lhs.lineNumber < rhs.lineNumber
    }
}

public struct DiscoveredEnvVariable: Codable, Sendable, Equatable {
    public let name: String
    public let rawValue: String
    public let literalValue: String?
    public let isDynamicExpression: Bool
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int

    public init(
        name: String,
        rawValue: String,
        literalValue: String?,
        isDynamicExpression: Bool,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int
    ) {
        self.name = name
        self.rawValue = rawValue
        self.literalValue = literalValue
        self.isDynamicExpression = isDynamicExpression
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
    }
}

public struct ShellVersionManagerConflict: Codable, Sendable, Equatable {
    public let manager: String
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int
    public let lineSnippet: String

    public init(
        manager: String,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int,
        lineSnippet: String
    ) {
        self.manager = manager
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
        self.lineSnippet = lineSnippet
    }
}

public enum ShellInitOrderStatus: String, Codable, Sendable, Equatable {
    case optimal
    case outOfOrder
    case missingBrew
    case missingVfox
    case bothMissing
}

public struct ZshStartupFileSnapshot: Codable, Sendable, Equatable {
    public let role: ZshStartupFileRole
    public let filePath: String
    public let exists: Bool
    public let isSymlink: Bool
    public let symlinkTarget: String?
    public let redactedPreview: String
    public let lineCount: Int

    public init(
        role: ZshStartupFileRole,
        filePath: String,
        exists: Bool,
        isSymlink: Bool,
        symlinkTarget: String?,
        redactedPreview: String,
        lineCount: Int
    ) {
        self.role = role
        self.filePath = filePath
        self.exists = exists
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.redactedPreview = redactedPreview
        self.lineCount = lineCount
    }
}

public struct ZshStartupChainScanResult: Codable, Sendable, Equatable {
    public let files: [ZshStartupFileSnapshot]
    public let targetZshrcPreview: String
    public let exportedVariables: [DiscoveredEnvVariable]
    public let effectiveLiteralExports: [String: String]
    public let dynamicExportNames: [String]
    public let pathDefinitions: [ShellLineReference]
    public let brewShellenvLocations: [ShellLineReference]
    public let vfoxActivateLocations: [ShellLineReference]
    public let initOrderStatus: ShellInitOrderStatus
    public let conflicts: [ShellVersionManagerConflict]
    public let hasManagedFence: Bool
    public let diagnosticSummary: String

    public init(
        files: [ZshStartupFileSnapshot],
        targetZshrcPreview: String,
        exportedVariables: [DiscoveredEnvVariable],
        effectiveLiteralExports: [String: String],
        dynamicExportNames: [String],
        pathDefinitions: [ShellLineReference],
        brewShellenvLocations: [ShellLineReference],
        vfoxActivateLocations: [ShellLineReference],
        initOrderStatus: ShellInitOrderStatus,
        conflicts: [ShellVersionManagerConflict],
        hasManagedFence: Bool,
        diagnosticSummary: String
    ) {
        self.files = files
        self.targetZshrcPreview = targetZshrcPreview
        self.exportedVariables = exportedVariables
        self.effectiveLiteralExports = effectiveLiteralExports
        self.dynamicExportNames = dynamicExportNames
        self.pathDefinitions = pathDefinitions
        self.brewShellenvLocations = brewShellenvLocations
        self.vfoxActivateLocations = vfoxActivateLocations
        self.initOrderStatus = initOrderStatus
        self.conflicts = conflicts
        self.hasManagedFence = hasManagedFence
        self.diagnosticSummary = diagnosticSummary
    }
}

// MARK: - Modern Terminal & CLI Preset Catalog

public struct ShellToolPreset: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let summary: String
    public let packageKind: PackageKind
    public let brewToken: String
    public let companionCaskToken: String?
    public let shellInitSnippet: String?

    public init(
        id: String,
        displayName: String,
        summary: String,
        packageKind: PackageKind,
        brewToken: String,
        companionCaskToken: String? = nil,
        shellInitSnippet: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.summary = summary
        self.packageKind = packageKind
        self.brewToken = brewToken
        self.companionCaskToken = companionCaskToken
        self.shellInitSnippet = shellInitSnippet
    }
}

// MARK: - Diff Preview & Write Outcomes

public struct TextChangePreview: Sendable, Equatable {
    public let targetPath: String
    public let previousContent: String
    public let proposedContent: String
    public let unifiedDiff: String
    public let hasChanges: Bool

    public init(
        targetPath: String,
        previousContent: String,
        proposedContent: String,
        unifiedDiff: String,
        hasChanges: Bool
    ) {
        self.targetPath = targetPath
        self.previousContent = previousContent
        self.proposedContent = proposedContent
        self.unifiedDiff = unifiedDiff
        self.hasChanges = hasChanges
    }
}

public struct ShellConfigWriteResult: Sendable, Equatable {
    public let fileURL: URL
    public let backupURL: URL?
    public let renderedContent: String
    public let unifiedDiff: String
    public let changed: Bool

    public init(
        fileURL: URL,
        backupURL: URL?,
        renderedContent: String,
        unifiedDiff: String,
        changed: Bool
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL
        self.renderedContent = renderedContent
        self.unifiedDiff = unifiedDiff
        self.changed = changed
    }
}

// MARK: - ShellConfigStore

/// Manages subshell-free Zsh startup chain scanning, safe `$HOME/.config/cmdrack/shell.zsh`
/// rendering with `/bin/zsh -n` validation, idempotent `.zshrc` fenced-block injection/removal,
/// and modern terminal/CLI preset delegation.
public struct ShellConfigStore: Sendable {
    public static let fenceStartMarker = "# >>> cmdrack initialize >>>"
    public static let fenceEndMarker = "# <<< cmdrack initialize <<<"

    /// Protected environment variables that cannot be overwritten by managed custom env entries.
    public static let forbiddenEnvVarNames: Set<String> = ["PATH", "HOME", "SHELL"]

    /// Managed 4-line fenced block injected into target `.zshrc`.
    public static let managedFencedBlockLines: [String] = [
        fenceStartMarker,
        "# Managed by CmdRack — edit managed entries in CmdRack instead of this block.",
        #"[ -f "$HOME/.config/cmdrack/shell.zsh" ] && [ -r "$HOME/.config/cmdrack/shell.zsh" ] && source "$HOME/.config/cmdrack/shell.zsh""#,
        fenceEndMarker,
    ]

    public static var managedFencedBlock: String {
        managedFencedBlockLines.joined(separator: "\n")
    }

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

    public let paths: AppPaths
    public let commandRunner: any CommandRunning
    public let eventBus: RackEventBus?
    public let stateStore: StateStore?

    private static let pathSerializers = ShellPathAsyncSerializerTable()

    public init(
        paths: AppPaths = .live(),
        commandRunner: any CommandRunning = StructuredPipeRunner(),
        eventBus: RackEventBus? = nil,
        stateStore: StateStore? = nil
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.eventBus = eventBus
        self.stateStore = stateStore
    }

    // MARK: - 1. Subshell-Free Zsh Startup Chain Scanner

    /// Statically scans `$ZDOTDIR/.zshenv` -> `$ZDOTDIR/.zprofile` -> `$ZDOTDIR/.zshrc` without
    /// spawning any interactive or login subshell.
    public func scanStartupChain() throws(RackError) -> ZshStartupChainScanResult {
        let targets: [(ZshStartupFileRole, URL)] = [
            (.zshenv, paths.targetZshenvURL),
            (.zprofile, paths.targetZprofileURL),
            (.zshrc, paths.targetZshrcURL),
        ]

        var snapshots: [ZshStartupFileSnapshot] = []
        var exportedVariables: [DiscoveredEnvVariable] = []
        var effectiveLiteralExports: [String: String] = [:]
        var dynamicExportNames: [String] = []
        var seenDynamicNames: Set<String> = []
        var pathDefinitions: [ShellLineReference] = []
        var brewLocations: [ShellLineReference] = []
        var vfoxLocations: [ShellLineReference] = []
        var orderedBrewLocations: [OrderedInitLocation] = []
        var orderedVfoxLocations: [OrderedInitLocation] = []
        var conflicts: [ShellVersionManagerConflict] = []
        var targetZshrcPreview = ""
        var hasManagedFence = false

        for (role, url) in targets {
            let status = UnsafeDarwinBridge.inspectPath(url.path)
            let symlinkTarget: String? =
                if status.exists && status.isSymlink {
                    try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)
                } else {
                    nil
                }

            let rawContent: String
            let fileExistsOnDisk: Bool
            if status.exists && FileManager.default.fileExists(atPath: url.path) {
                rawContent = try Self.readLossyUTF8File(at: url)
                fileExistsOnDisk = true
            } else {
                rawContent = ""
                fileExistsOnDisk = false
            }

            let lines = Self.splitLinesPreservingEmpty(rawContent)
            let redactedPreview = Self.redactShellPreview(rawContent)
            var zshrcManagedFence: ManagedFenceMatch?

            if role == .zshrc {
                targetZshrcPreview = redactedPreview
                zshrcManagedFence = try? Self.locateManagedFence(in: rawContent)
                hasManagedFence = zshrcManagedFence != nil
            }

            snapshots.append(
                ZshStartupFileSnapshot(
                    role: role,
                    filePath: url.path,
                    exists: status.exists,
                    isSymlink: status.isSymlink,
                    symlinkTarget: symlinkTarget,
                    redactedPreview: redactedPreview,
                    lineCount: fileExistsOnDisk ? lines.count : 0
                )
            )

            guard fileExistsOnDisk else { continue }

            for (index, rawLine) in lines.enumerated() {
                let lineNumber = index + 1
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") {
                    continue
                }

                let codePart = Self.stripInlineComment(trimmed)
                let redactedLine = Self.redactShellPreview(trimmed)

                // Detect PATH / path definitions.
                if Self.isPathDefinitionLine(codePart) {
                    pathDefinitions.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine
                        )
                    )
                }

                // Extract top-level export / variable definitions (redacting credentials and clearing overwritten literals).
                if let parsed = Self.parseExportStatement(
                    codePart,
                    filePath: url.path,
                    fileRole: role,
                    lineNumber: lineNumber
                ) {
                    exportedVariables.append(parsed.variable)
                    if parsed.containsCredential {
                        effectiveLiteralExports.removeValue(forKey: parsed.variable.name)
                    } else if let literal = parsed.variable.literalValue {
                        effectiveLiteralExports[parsed.variable.name] = literal
                    } else if parsed.variable.isDynamicExpression {
                        effectiveLiteralExports.removeValue(forKey: parsed.variable.name)
                        if seenDynamicNames.insert(parsed.variable.name).inserted {
                            dynamicExportNames.append(parsed.variable.name)
                        }
                    }
                }

                // Detect `brew shellenv`.
                if Self.isBrewShellenvLine(codePart) {
                    let guarded = Self.isConditionalBrewGuardLine(codePart)
                    brewLocations.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine,
                            isConditionalGuard: guarded
                        )
                    )
                    orderedBrewLocations.append(
                        OrderedInitLocation(
                            fileRole: role,
                            anchorLine: lineNumber,
                            sourcedSubLine: 0,
                            isConditionalGuard: guarded
                        )
                    )
                }

                // Detect `vfox activate zsh`.
                if Self.isVfoxActivateLine(codePart) {
                    vfoxLocations.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine
                        )
                    )
                    orderedVfoxLocations.append(
                        OrderedInitLocation(
                            fileRole: role,
                            anchorLine: lineNumber,
                            sourcedSubLine: 0,
                            isConditionalGuard: false
                        )
                    )
                }

                // Detect conflicting version managers.
                for manager in Self.detectConflictingVersionManagers(in: codePart) {
                    conflicts.append(
                        ShellVersionManagerConflict(
                            manager: manager,
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineSnippet: redactedLine
                        )
                    )
                }
            }

            // Account for Brew / vfox initializers sourced via the managed `.zshrc` fence at its chain position.
            if role == .zshrc,
                let fence = zshrcManagedFence,
                Self.fenceSourcesManagedShell(fence.body),
                FileManager.default.isReadableFile(atPath: paths.managedShellFileURL.path),
                let managedContent = try? Self.readLossyUTF8File(at: paths.managedShellFileURL)
            {
                let managedLines = Self.splitLinesPreservingEmpty(managedContent)
                for (managedIndex, rawManagedLine) in managedLines.enumerated() {
                    let managedLineNumber = managedIndex + 1
                    let trimmed = rawManagedLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") {
                        continue
                    }
                    let codePart = Self.stripInlineComment(trimmed)
                    let redactedLine = Self.redactShellPreview(trimmed)

                    if Self.isBrewShellenvLine(codePart) {
                        let guarded = Self.isConditionalBrewGuardLine(codePart)
                        brewLocations.append(
                            ShellLineReference(
                                filePath: paths.managedShellFileURL.path,
                                fileRole: .zshrc,
                                lineNumber: managedLineNumber,
                                lineContent: redactedLine,
                                isConditionalGuard: guarded
                            )
                        )
                        orderedBrewLocations.append(
                            OrderedInitLocation(
                                fileRole: .zshrc,
                                anchorLine: fence.startLineNumber,
                                sourcedSubLine: managedLineNumber,
                                isConditionalGuard: guarded
                            )
                        )
                    }

                    if Self.isVfoxActivateLine(codePart) {
                        vfoxLocations.append(
                            ShellLineReference(
                                filePath: paths.managedShellFileURL.path,
                                fileRole: .zshrc,
                                lineNumber: managedLineNumber,
                                lineContent: redactedLine
                            )
                        )
                        orderedVfoxLocations.append(
                            OrderedInitLocation(
                                fileRole: .zshrc,
                                anchorLine: fence.startLineNumber,
                                sourcedSubLine: managedLineNumber,
                                isConditionalGuard: false
                            )
                        )
                    }
                }
            }
        }

        let initOrderStatus = Self.evaluateInitOrder(
            brewLocations: orderedBrewLocations,
            vfoxLocations: orderedVfoxLocations
        )
        let diagnosticSummary = Self.buildDiagnosticSummary(
            initOrderStatus: initOrderStatus,
            conflicts: conflicts,
            dynamicExportNames: dynamicExportNames,
            hasManagedFence: hasManagedFence
        )

        return ZshStartupChainScanResult(
            files: snapshots,
            targetZshrcPreview: targetZshrcPreview,
            exportedVariables: exportedVariables,
            effectiveLiteralExports: effectiveLiteralExports,
            dynamicExportNames: dynamicExportNames,
            pathDefinitions: pathDefinitions,
            brewShellenvLocations: brewLocations,
            vfoxActivateLocations: vfoxLocations,
            initOrderStatus: initOrderStatus,
            conflicts: conflicts,
            hasManagedFence: hasManagedFence,
            diagnosticSummary: diagnosticSummary
        )
    }

    // MARK: - 2. Validation & POSIX Quoting Helpers

    /// Validates a POSIX shell environment variable identifier (`^[A-Za-z_][A-Za-z0-9_]*$`)
    /// and rejects protected overrides (`PATH`, `HOME`, `SHELL`).
    public static func validateEnvVarName(_ name: String) throws(RackError) {
        guard isValidPOSIXIdentifier(name) else {
            throw .invalidEnvVarName(name: name)
        }
        if forbiddenEnvVarNames.contains(name) {
            throw .forbiddenEnvVarOverwrite(name: name)
        }
    }

    public static func isValidPOSIXIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let validFirst =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validFirst else { return false }

        for scalar in name.unicodeScalars.dropFirst() {
            let val = scalar.value
            let isValidChar =
                (val >= 0x41 && val <= 0x5A)
                || (val >= 0x61 && val <= 0x7A)
                || (val >= 0x30 && val <= 0x39)
                || scalar == "_"
            if !isValidChar {
                return false
            }
        }
        return true
    }

    public static func isValidZshAliasOrFunctionName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let validFirst =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validFirst, name.count <= 64 else { return false }

        for scalar in name.unicodeScalars.dropFirst() {
            let val = scalar.value
            let isValidChar =
                (val >= 0x41 && val <= 0x5A)
                || (val >= 0x61 && val <= 0x7A)
                || (val >= 0x30 && val <= 0x39)
                || scalar == "_"
                || scalar == "-"
                || scalar == "."
            if !isValidChar {
                return false
            }
        }
        return true
    }

    /// Escapes an arbitrary string using POSIX single-quoting (`'` -> `'\''`).
    public static func posixSingleQuoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    // MARK: - 3. Managed `$HOME/.config/cmdrack/shell.zsh` Rendering & Atomic Write

    /// Renders `$HOME/.config/cmdrack/shell.zsh` in the exact locked 5-section order:
    /// 1. Conditional `brew shellenv`
    /// 2. Custom environment variables (POSIX identifier + protected var guard + single-quoted values)
    /// 3. Modern CLI tool preset initializers
    /// 4. Conditional `vfox activate zsh`
    /// 5. Custom aliases and collision-safe Zsh quick-launch `function` wrappers
    public func renderManagedShellScript(
        entries: [ShellEntry],
        launchAliases: [LaunchAlias] = [],
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil
    ) throws(RackError) -> String {
        let resolvedPrefix = brewPrefixPath ?? defaultManagedBrewPrefixPath()
        let brewBinDir = "\(resolvedPrefix)/bin"
        let brewExecutable = "\(brewBinDir)/brew"

        let orderedEntries =
            entries
            .filter(\.enabled)
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder {
                    return lhs.sortOrder < rhs.sortOrder
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        let envEntries = orderedEntries.filter { $0.kind == .env }
        let presetEntries = orderedEntries.filter { $0.kind == .presetInit }
        let aliasEntries = orderedEntries.filter { $0.kind == .alias }
        let terminalLaunchAliases =
            launchAliases
            .filter { $0.enabled && $0.syncTerminalFunc }
            .sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }

        var sections: [String] = []
        sections.append(
            """
            # CmdRack Managed Zsh Configuration
            # Generated by CmdRack — manual edits will be overwritten on next save.
            """
        )

        // Section 1: Conditional `brew shellenv` (never overrides an already-configured PATH containing brew bin).
        var sec1Lines = ["# [1/5] Homebrew Environment"]
        if includeBrewShellenv {
            let brewLine: String
            if resolvedPrefix == AppPaths.defaultHomebrewPrefix {
                brewLine =
                    #"[[ -x /opt/homebrew/bin/brew && ":$PATH:" != *":/opt/homebrew/bin:"* ]] && eval "$(/opt/homebrew/bin/brew shellenv)""#
            } else {
                let quotedExec = Self.posixSingleQuoted(brewExecutable)
                let escapedBinDir = Self.escapeDoubleQuoted(brewBinDir)
                brewLine =
                    "[[ -x \(quotedExec) && \":$PATH:\" != *\":\(escapedBinDir):\"* ]] "
                    + "&& eval \"$(\(quotedExec) shellenv)\""
            }
            sec1Lines.append(brewLine)
        }
        sections.append(sec1Lines.joined(separator: "\n"))

        // Section 2: Custom Environment Variables.
        var sec2Lines = ["# [2/5] Managed Environment Variables"]
        for entry in envEntries {
            try Self.validateEnvVarName(entry.name)
            guard !entry.value.contains("\0") else {
                throw .shellSyntaxInvalid(stderr: "Environment variable '\(entry.name)' value contains a NUL byte.")
            }
            sec2Lines.append("export \(entry.name)=\(Self.posixSingleQuoted(entry.value))")
        }
        sections.append(sec2Lines.joined(separator: "\n"))

        // Section 3: Modern CLI Tool Preset Initializers.
        var sec3Lines = ["# [3/5] Modern CLI Tool Presets"]
        for entry in presetEntries {
            let snippet = Self.resolvePresetInitSnippet(for: entry)
            guard !snippet.isEmpty else { continue }
            guard !snippet.contains("\0") else {
                throw .shellSyntaxInvalid(stderr: "Preset snippet '\(entry.name)' contains a NUL byte.")
            }
            sec3Lines.append(snippet)
        }
        sections.append(sec3Lines.joined(separator: "\n"))

        // Section 4: Conditional `vfox activate zsh` (always strictly after `brew shellenv`).
        var sec4Lines = ["# [4/5] vfox Runtime Manager"]
        if includeVfoxActivate {
            sec4Lines.append(#"(( $+commands[vfox] )) && eval "$(vfox activate zsh)""#)
        }
        sections.append(sec4Lines.joined(separator: "\n"))

        // Section 5: Custom Aliases & Collision-Safe Quick-Launch Functions.
        var sec5Lines = ["# [5/5] Custom Aliases & Quick-Launch Functions"]
        for entry in aliasEntries {
            guard Self.isValidZshAliasOrFunctionName(entry.name) else {
                throw .shellSyntaxInvalid(stderr: "Invalid Zsh alias name '\(entry.name)'.")
            }
            guard !entry.value.contains("\0") else {
                throw .shellSyntaxInvalid(stderr: "Alias '\(entry.name)' value contains a NUL byte.")
            }
            sec5Lines.append("alias \(entry.name)=\(Self.posixSingleQuoted(entry.value))")
        }

        for launchAlias in terminalLaunchAliases {
            let name = launchAlias.alias
            guard Self.isValidZshAliasOrFunctionName(name) else {
                throw .shellSyntaxInvalid(stderr: "Invalid quick-launch function name '\(name)'.")
            }
            guard !launchAlias.targetPath.contains("\0") else {
                throw .shellSyntaxInvalid(stderr: "Quick-launch target path for '\(name)' contains a NUL byte.")
            }
            let quotedAppPath = Self.posixSingleQuoted(launchAlias.targetPath)
            let functionLine =
                "(( ! $+commands[\(name)] && ! $+aliases[\(name)] && ! $+builtins[\(name)] && ! $+functions[\(name)] )) "
                + "&& function \(name) { open -a \(quotedAppPath) \"$@\"; }"
            sec5Lines.append(functionLine)
        }
        sections.append(sec5Lines.joined(separator: "\n"))

        return sections.joined(separator: "\n\n") + "\n"
    }

    /// Generates a unified diff preview for writing `$HOME/.config/cmdrack/shell.zsh`.
    public func previewManagedShellScript(
        entries: [ShellEntry],
        launchAliases: [LaunchAlias] = [],
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil
    ) throws(RackError) -> TextChangePreview {
        let proposed = try renderManagedShellScript(
            entries: entries,
            launchAliases: launchAliases,
            includeBrewShellenv: includeBrewShellenv,
            includeVfoxActivate: includeVfoxActivate,
            brewPrefixPath: brewPrefixPath
        )
        let targetURL = paths.managedShellFileURL
        let previous: String
        if FileManager.default.fileExists(atPath: targetURL.path) {
            previous = try Self.readLossyUTF8File(at: targetURL)
        } else {
            previous = ""
        }
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previous,
            newText: proposed,
            fileName: targetURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: targetURL.path,
            previousContent: previous,
            proposedContent: proposed,
            unifiedDiff: diff,
            hasChanges: previous != proposed
        )
    }

    /// Renders, validates via `/bin/zsh -n`, backs up existing `shell.zsh`, atomically writes
    /// `$HOME/.config/cmdrack/shell.zsh` (`0o600`), and publishes `.shellConfigChanged`.
    /// Serialized FIFO per canonical `shell.zsh` path so slower syntax checks can never overwrite newer writes.
    @discardableResult
    public func writeManagedShellScript(
        entries: [ShellEntry],
        launchAliases: [LaunchAlias] = [],
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await Self.pathSerializers.withLock(for: paths.managedShellFileURL) {
            () async throws(RackError) -> ShellConfigWriteResult in
            try await self.writeManagedShellScriptUnlocked(
                entries: entries,
                launchAliases: launchAliases,
                includeBrewShellenv: includeBrewShellenv,
                includeVfoxActivate: includeVfoxActivate,
                brewPrefixPath: brewPrefixPath,
                now: now
            )
        }
    }

    /// Reads current enabled `ShellEntry` and `LaunchAlias` rows from `stateStore` and writes `shell.zsh`,
    /// holding the per-path FIFO serializer across the full `StateStore` snapshot -> `zsh -n` -> commit sequence.
    @discardableResult
    public func syncManagedShellFromStateStore(
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        guard let stateStore else {
            throw .databaseError(detail: "ShellConfigStore was initialized without a StateStore.")
        }
        return try await syncManagedShell(
            from: stateStore,
            includeBrewShellenv: includeBrewShellenv,
            includeVfoxActivate: includeVfoxActivate,
            brewPrefixPath: brewPrefixPath,
            now: now
        )
    }

    /// Serializes snapshot reading from `store`, rendering, `/bin/zsh -n` validation, backup, and
    /// atomic replacement of `shell.zsh` per canonical destination path.
    @discardableResult
    internal func syncManagedShell(
        from store: StateStore,
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await Self.pathSerializers.withLock(for: paths.managedShellFileURL) {
            () async throws(RackError) -> ShellConfigWriteResult in
            let entries = try store.listShellEntries(enabledOnly: true)
            let aliases = try store.listLaunchAliases(enabledOnly: true)
            return try await self.writeManagedShellScriptUnlocked(
                entries: entries,
                launchAliases: aliases,
                includeBrewShellenv: includeBrewShellenv,
                includeVfoxActivate: includeVfoxActivate,
                brewPrefixPath: brewPrefixPath,
                now: now
            )
        }
    }

    /// Atomically validates, writes `$HOME/.config/cmdrack/shell.zsh`, and commits a `ShellEntry`
    /// upsert or deletion inside the per-path FIFO serializer so concurrent syncs cannot overwrite
    /// the change. Rolls back `shell.zsh` if the `StateStore` commit throws.
    @discardableResult
    public func applyManagedShellEntryMutation(
        upsert entryToUpsert: ShellEntry? = nil,
        deleteID: String? = nil,
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await applyManagedShellEntryMutation(
            upsert: entryToUpsert,
            deleteID: deleteID,
            includeBrewShellenv: includeBrewShellenv,
            includeVfoxActivate: includeVfoxActivate,
            brewPrefixPath: brewPrefixPath,
            now: now,
            onBeforeStateCommitForTesting: nil
        )
    }

    @discardableResult
    internal func applyManagedShellEntryMutation(
        upsert entryToUpsert: ShellEntry? = nil,
        deleteID: String? = nil,
        includeBrewShellenv: Bool = true,
        includeVfoxActivate: Bool = true,
        brewPrefixPath: String? = nil,
        now: Date = Date(),
        onBeforeStateCommitForTesting: (@Sendable () throws(RackError) -> Void)?
    ) async throws(RackError) -> ShellConfigWriteResult {
        guard let stateStore else {
            throw .databaseError(detail: "ShellConfigStore was initialized without a StateStore.")
        }

        let fileURL = paths.managedShellFileURL
        return try await Self.pathSerializers.withLock(for: fileURL) {
            () async throws(RackError) -> ShellConfigWriteResult in
            var proposedEntries = try stateStore.listShellEntries(enabledOnly: false)
            if let deleteID {
                proposedEntries.removeAll { $0.id == deleteID }
            }
            if let entryToUpsert {
                if let existingIndex = proposedEntries.firstIndex(where: { $0.id == entryToUpsert.id }) {
                    proposedEntries[existingIndex] = entryToUpsert
                } else {
                    proposedEntries.append(entryToUpsert)
                }
            }
            let launchAliases = try stateStore.listLaunchAliases(enabledOnly: true)

            // Snapshot existing file bytes & permissions inside the lock for exact rollback if DB commit fails.
            let preStatus = UnsafeDarwinBridge.inspectPath(fileURL.path)
            let preExistingBytes: Data?
            let preExistingPermissions: UInt16
            if preStatus.exists && !preStatus.isSymlink {
                preExistingBytes = try Self.readOptionalBytes(at: fileURL)
                preExistingPermissions = preStatus.permissions ?? 0o600
            } else {
                preExistingBytes = nil
                preExistingPermissions = 0o600
            }

            let writeResult = try await self.writeManagedShellScriptUnlocked(
                entries: proposedEntries,
                launchAliases: launchAliases,
                includeBrewShellenv: includeBrewShellenv,
                includeVfoxActivate: includeVfoxActivate,
                brewPrefixPath: brewPrefixPath,
                now: now,
                publishEvent: false
            )

            do throws(RackError) {
                try onBeforeStateCommitForTesting?()
                if let deleteID {
                    try stateStore.deleteShellEntry(id: deleteID)
                }
                if let entryToUpsert {
                    try stateStore.upsertShellEntry(entryToUpsert)
                }
            } catch {
                if let preExistingBytes {
                    try? UnsafeDarwinBridge.createSecureFileAtomically(
                        atPath: fileURL.path,
                        permissions: preExistingPermissions,
                        contents: preExistingBytes
                    )
                } else {
                    try? FileManager.default.removeItem(at: fileURL)
                }
                throw error
            }

            await self.eventBus?.publish(.shellConfigChanged(timestamp: now))
            return writeResult
        }
    }

    private func writeManagedShellScriptUnlocked(
        entries: [ShellEntry],
        launchAliases: [LaunchAlias],
        includeBrewShellenv: Bool,
        includeVfoxActivate: Bool,
        brewPrefixPath: String?,
        now: Date,
        publishEvent: Bool = true
    ) async throws(RackError) -> ShellConfigWriteResult {
        let rendered = try renderManagedShellScript(
            entries: entries,
            launchAliases: launchAliases,
            includeBrewShellenv: includeBrewShellenv,
            includeVfoxActivate: includeVfoxActivate,
            brewPrefixPath: brewPrefixPath
        )

        let dirURL = paths.managedShellDirURL
        let fileURL = paths.managedShellFileURL

        try Self.ensureNonSymlinkDirectory(at: dirURL)

        let existingStatus = UnsafeDarwinBridge.inspectPath(fileURL.path)
        if existingStatus.exists && existingStatus.isSymlink {
            let dest = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: fileURL.path, target: dest)
        }

        let previousContent: String
        if existingStatus.exists {
            previousContent = try Self.readLossyUTF8File(at: fileURL)
        } else {
            previousContent = ""
        }

        // Write candidate file and run `/bin/zsh -n <candidate>` before replacing live `shell.zsh`.
        try await validateZshSyntax(of: rendered, inDirectory: dirURL)

        let backupURL: URL?
        if existingStatus.exists {
            backupURL = try createBackup(of: fileURL, filename: "shell.zsh", now: now)
        } else {
            backupURL = nil
        }

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: fileURL.path,
            permissions: 0o600,
            contents: Data(rendered.utf8)
        )

        if publishEvent {
            await eventBus?.publish(.shellConfigChanged(timestamp: now))
        }

        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previousContent,
            newText: rendered,
            fileName: fileURL.lastPathComponent
        )
        return ShellConfigWriteResult(
            fileURL: fileURL,
            backupURL: backupURL,
            renderedContent: rendered,
            unifiedDiff: diff,
            changed: previousContent != rendered
        )
    }

    // MARK: - 4. Target `.zshrc` Fenced-Block Injection & Removal

    /// Computes the proposed `.zshrc` content and unified diff preview for inserting/updating
    /// the CmdRack 4-line managed fence without mutating disk.
    public func previewManagedFenceInjection() throws(RackError) -> TextChangePreview {
        let targetURL = paths.targetZshrcURL
        let previous: String
        if FileManager.default.fileExists(atPath: targetURL.path) {
            previous = try Self.readStrictUTF8File(at: targetURL).text
        } else {
            previous = ""
        }
        let proposed = try Self.applyManagedFence(to: previous)
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previous,
            newText: proposed,
            fileName: targetURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: targetURL.path,
            previousContent: previous,
            proposedContent: proposed,
            unifiedDiff: diff,
            hasChanges: previous != proposed
        )
    }

    /// Computes the proposed `.zshrc` content and unified diff preview for cleanly removing
    /// the CmdRack managed fence without mutating disk.
    public func previewManagedFenceRemoval() throws(RackError) -> TextChangePreview {
        let targetURL = paths.targetZshrcURL
        let previous: String
        if FileManager.default.fileExists(atPath: targetURL.path) {
            previous = try Self.readStrictUTF8File(at: targetURL).text
        } else {
            previous = ""
        }
        let proposed = try Self.removeManagedFence(from: previous)
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previous,
            newText: proposed,
            fileName: targetURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: targetURL.path,
            previousContent: previous,
            proposedContent: proposed,
            unifiedDiff: diff,
            hasChanges: previous != proposed
        )
    }

    /// Idempotently injects or updates the CmdRack fenced block inside `paths.targetZshrcURL`.
    /// Guards symlinks via `lstat`, validates via `/bin/zsh -n`, backs up existing `.zshrc`,
    /// writes atomically, and publishes `.shellConfigChanged`.
    @discardableResult
    public func injectManagedFenceIntoZshrc(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await mutateTargetZshrc(
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onAfterSyntaxCheckForTesting: nil,
            transform: Self.applyManagedFence(to:)
        )
    }

    /// Cleanly removes the CmdRack fenced block from `paths.targetZshrcURL` while leaving
    /// all user configuration outside the fence intact.
    @discardableResult
    public func removeManagedFenceFromZshrc(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await mutateTargetZshrc(
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onAfterSyntaxCheckForTesting: nil,
            transform: Self.removeManagedFence(from:)
        )
    }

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

    // MARK: - Private Implementation Helpers

    private func defaultManagedBrewPrefixPath() -> String {
        paths.homebrewPrefixURL.path
    }

    internal func mutateTargetZshrc(
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String? = nil,
        now: Date,
        onAfterSyntaxCheckForTesting: (@Sendable () -> Void)?,
        transform: @Sendable (String) throws(RackError) -> String
    ) async throws(RackError) -> ShellConfigWriteResult {
        let configuredURL = paths.targetZshrcURL

        return try await Self.pathSerializers.withLock(for: configuredURL) {
            () async throws(RackError) -> ShellConfigWriteResult in
            let writeURL = try Self.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            let targetExists = FileManager.default.fileExists(atPath: writeURL.path)
            let originalData: Data?
            let previousContent: String
            if targetExists {
                let strict = try Self.readStrictUTF8File(at: writeURL)
                originalData = strict.data
                previousContent = strict.text
            } else {
                originalData = nil
                previousContent = ""
            }

            let proposedContent = try transform(previousContent)
            let diff = UnifiedDiffBuilder.makeUnifiedDiff(
                oldText: previousContent,
                newText: proposedContent,
                fileName: configuredURL.lastPathComponent
            )

            guard proposedContent != previousContent else {
                return ShellConfigWriteResult(
                    fileURL: writeURL,
                    backupURL: nil,
                    renderedContent: proposedContent,
                    unifiedDiff: diff,
                    changed: false
                )
            }

            let parentDir = writeURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            } catch {
                throw .ioError(path: parentDir.path, detail: error.localizedDescription)
            }

            try await self.validateZshSyntax(of: proposedContent, inDirectory: parentDir)

            onAfterSyntaxCheckForTesting?()

            // Re-verify symlink target and live bytes match the validated snapshot before backup & commit.
            let liveWriteURL = try Self.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            guard liveWriteURL == writeURL else {
                let currentDestination =
                    (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path)) ?? liveWriteURL.path
                throw .configSymlinkDetected(path: configuredURL.path, target: currentDestination)
            }
            let liveData = try Self.readOptionalBytes(at: writeURL)
            guard liveData == originalData else {
                throw .ioError(
                    path: writeURL.path,
                    detail:
                        "Target .zshrc was modified concurrently during validation; retry to preserve external edits."
                )
            }

            let backupURL: URL? =
                if let originalData {
                    try self.createBackup(
                        contents: originalData,
                        filename: configuredURL.lastPathComponent,
                        now: now
                    )
                } else {
                    nil
                }

            let targetStat = UnsafeDarwinBridge.inspectPath(writeURL.path)
            let permissions = targetStat.permissions ?? 0o644

            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: writeURL.path,
                permissions: permissions,
                contents: Data(proposedContent.utf8)
            )

            await self.eventBus?.publish(.shellConfigChanged(timestamp: now))

            return ShellConfigWriteResult(
                fileURL: writeURL,
                backupURL: backupURL,
                renderedContent: proposedContent,
                unifiedDiff: diff,
                changed: true
            )
        }
    }

    internal static func resolveAuthorizedConfigWriteURL(
        configuredURL: URL,
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String?
    ) throws(RackError) -> URL {
        let status = UnsafeDarwinBridge.inspectPath(configuredURL.path)
        guard status.exists && status.isSymlink else {
            return configuredURL
        }
        let destination =
            (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path)) ?? "<unknown>"
        guard allowSymlinkTargetWrite else {
            throw .configSymlinkDetected(path: configuredURL.path, target: destination)
        }
        let resolvedURL = configuredURL.resolvingSymlinksInPath().standardizedFileURL
        if let expectedSymlinkTarget {
            let expectedCanonical = URL(fileURLWithPath: expectedSymlinkTarget)
                .resolvingSymlinksInPath().standardizedFileURL.path
            if destination != expectedSymlinkTarget && resolvedURL.path != expectedCanonical {
                throw .configSymlinkDetected(path: configuredURL.path, target: destination)
            }
        }
        return resolvedURL
    }

    private func validateZshSyntax(of script: String, inDirectory directoryURL: URL) async throws(RackError) {
        let candidateName = ".cmdrack.zshcheck.\(UUID().uuidString).zsh"
        let candidateURL = directoryURL.appendingPathComponent(candidateName, isDirectory: false)

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: candidateURL.path,
            permissions: 0o600,
            contents: Data(script.utf8),
            fsyncBeforeRename: false
        )
        defer {
            try? FileManager.default.removeItem(at: candidateURL)
        }

        // Explicitly invoke `/bin/zsh` with `["-n", candidatePath]` for static syntax validation only.
        let spec = CommandSpec(
            executablePath: "/bin/zsh",
            arguments: ["-n", candidateURL.path],
            timeout: .seconds(10),
            acceptedExitCodes: [0]
        )

        do throws(RackError) {
            let output = try await commandRunner.run(spec)
            if output.exitCode != 0 {
                if Self.isValidatorRunnerFailureExitCode(output.exitCode) {
                    let detail = Self.formatSyntaxErrorDetail(output.stderrString, exitCode: output.exitCode)
                    throw .commandFailed(
                        command: "/bin/zsh -n",
                        exitCode: output.exitCode,
                        stderrSummary: detail
                    )
                }
                let detail = Self.formatSyntaxErrorDetail(output.stderrString, exitCode: output.exitCode)
                throw .shellSyntaxInvalid(stderr: detail)
            }
        } catch {
            switch error {
            case .shellSyntaxInvalid:
                throw error
            case let .commandFailed(_, exitCode, stderrSummary):
                if Self.isValidatorRunnerFailureExitCode(exitCode) {
                    throw error
                }
                let detail = Self.formatSyntaxErrorDetail(stderrSummary, exitCode: exitCode)
                throw .shellSyntaxInvalid(stderr: detail)
            default:
                throw error
            }
        }
    }

    private static func isValidatorRunnerFailureExitCode(_ exitCode: Int32) -> Bool {
        exitCode == StructuredPipeRunner.timeoutExitCode
            || exitCode < 0
            || exitCode == 126
            || exitCode == 127
    }

    private static func formatSyntaxErrorDetail(_ raw: String, exitCode: Int32) -> String {
        let trimmed = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(raw),
            maxLength: 400
        )
        return trimmed.isEmpty ? "zsh -n exited with status \(exitCode)." : trimmed
    }

    private func createBackup(of sourceURL: URL, filename: String, now: Date) throws(RackError) -> URL {
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
        } catch {
            throw .ioError(path: sourceURL.path, detail: error.localizedDescription)
        }
        return try createBackup(contents: data, filename: filename, now: now)
    }

    private func createBackup(contents data: Data, filename: String, now: Date) throws(RackError) -> URL {
        let stamp = Self.makeBackupTimestamp(from: now)
        let backupFolder = paths.backupsDirURL.appendingPathComponent(stamp, isDirectory: true)
        try Self.ensureNonSymlinkDirectory(at: paths.backupsDirURL, permissions: 0o700)
        try Self.ensureNonSymlinkDirectory(at: backupFolder, permissions: 0o700)

        return try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: backupFolder,
            preferredFilename: filename,
            permissions: 0o600,
            contents: data
        )
    }

    internal static func makeBackupTimestamp(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = Self.zeroPadded(c.year ?? 1970, width: 4)
        let month = Self.zeroPadded(c.month ?? 1, width: 2)
        let day = Self.zeroPadded(c.day ?? 1, width: 2)
        let hour = Self.zeroPadded(c.hour ?? 0, width: 2)
        let minute = Self.zeroPadded(c.minute ?? 0, width: 2)
        let second = Self.zeroPadded(c.second ?? 0, width: 2)
        return "\(year)\(month)\(day)T\(hour)\(minute)\(second)Z"
    }

    private static func zeroPadded(_ value: Int, width: Int) -> String {
        let raw = String(max(0, value))
        if raw.count >= width {
            return raw
        }
        return String(repeating: "0", count: width - raw.count) + raw
    }

    private static func ensureNonSymlinkDirectory(at url: URL, permissions: UInt16? = nil) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        if let permissions {
            try UnsafeDarwinBridge.setPermissionsOrThrow(permissions, atPath: url.path)
        }
    }

    private static func readLossyUTF8File(at url: URL) throws(RackError) -> String {
        do {
            let data = try Data(contentsOf: url)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private static func readStrictUTF8File(at url: URL) throws(RackError) -> (data: Data, text: String) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw .ioError(path: url.path, detail: "File is not valid UTF-8 and cannot be safely rewritten.")
        }
        return (data, text)
    }

    private static func readOptionalBytes(at url: URL) throws(RackError) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private static func resolvePresetInitSnippet(for entry: ShellEntry) -> String {
        let trimmedValue = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedValue.isEmpty {
            return trimmedValue
        }
        if let presetID = entry.presetID, let preset = preset(id: presetID), let snippet = preset.shellInitSnippet {
            return snippet
        }
        return ""
    }

    private static func escapeDoubleQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    // MARK: - Fenced Block Manipulation (Line-Anchored, CRLF-Preserving)

    private struct ManagedFenceMatch {
        let range: Range<String.Index>
        let startLineNumber: Int
        let body: String
    }

    private static func applyManagedFence(to original: String) throws(RackError) -> String {
        if let match = try locateManagedFence(in: original) {
            var updated = original
            updated.replaceSubrange(match.range, with: managedFencedBlock)
            return ensureTrailingNewline(updated)
        }

        if original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return managedFencedBlock + "\n"
        }

        let withLineBreak = original.unicodeScalars.last == "\n" ? original : original + "\n"
        let hasBlankSeparator =
            Self.utf8HasSuffix(withLineBreak, "\r\n\r\n")
            || Self.utf8HasSuffix(withLineBreak, "\r\n\n")
            || Self.utf8HasSuffix(withLineBreak, "\n\r\n")
            || Self.utf8HasSuffix(withLineBreak, "\n\n")
        let separator = hasBlankSeparator ? "" : "\n"
        return withLineBreak + separator + managedFencedBlock + "\n"
    }

    private static func removeManagedFence(from original: String) throws(RackError) -> String {
        guard let match = try locateManagedFence(in: original) else {
            return original
        }

        var prefixScalars = Substring(original[..<match.range.lowerBound]).unicodeScalars
        var suffixScalars = Substring(original[match.range.upperBound...]).unicodeScalars

        // Strip the single line break belonging to the closing fence line itself (using scalars so `\r\n` is 2 scalars).
        if suffixScalars.starts(with: "\r\n".unicodeScalars) {
            suffixScalars = suffixScalars.dropFirst(2)
        } else if suffixScalars.first == "\n" {
            suffixScalars = suffixScalars.dropFirst(1)
        }

        // Remove at most one separator blank line directly before the removed fence without altering CRLF lines.
        let prefixText = String(prefixScalars)
        if Self.utf8HasSuffix(prefixText, "\r\n\r\n") || Self.utf8HasSuffix(prefixText, "\n\r\n") {
            prefixScalars = prefixScalars.dropLast(2)
        } else if Self.utf8HasSuffix(prefixText, "\r\n\n") || Self.utf8HasSuffix(prefixText, "\n\n") {
            prefixScalars = prefixScalars.dropLast(1)
        }

        let combined = String(prefixScalars) + String(suffixScalars)
        if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ""
        }
        return combined
    }

    /// Locates the CmdRack managed fence strictly on standalone complete lines (allowing optional `\r`),
    /// rejecting ambiguous or malformed marker pairs (end before begin, duplicate begins/ends, unclosed begin).
    private static func locateManagedFence(in text: String) throws(RackError) -> ManagedFenceMatch? {
        var foundStart: (lowerBound: String.Index, lineNumber: Int)?
        var foundMatch: ManagedFenceMatch?

        let scalars = text.unicodeScalars
        var lineStart = scalars.startIndex
        var lineNumber = 0

        while lineStart < scalars.endIndex {
            lineNumber += 1
            let lineEnd: String.Index
            let nextLineStart: String.Index
            if let newlineIdx = scalars[lineStart...].firstIndex(of: "\n") {
                lineEnd = newlineIdx
                nextLineStart = scalars.index(after: newlineIdx)
            } else {
                lineEnd = scalars.endIndex
                nextLineStart = scalars.endIndex
            }

            var contentEnd = lineEnd
            if contentEnd > lineStart, scalars[scalars.index(before: contentEnd)] == "\r" {
                contentEnd = scalars.index(before: contentEnd)
            }

            let lineContent = String(scalars[lineStart..<contentEnd])
            if lineContent == fenceStartMarker {
                if foundStart != nil || foundMatch != nil {
                    throw .shellSyntaxInvalid(
                        stderr: "Duplicate CmdRack managed fence opening marker in target .zshrc.")
                }
                foundStart = (lineStart, lineNumber)
            } else if lineContent == fenceEndMarker {
                guard let start = foundStart else {
                    throw .shellSyntaxInvalid(
                        stderr: "Unexpected closing CmdRack fence marker without matching opening marker."
                    )
                }
                let body = String(scalars[start.lowerBound..<contentEnd])
                foundMatch = ManagedFenceMatch(
                    range: start.lowerBound..<contentEnd,
                    startLineNumber: start.lineNumber,
                    body: body
                )
                foundStart = nil
            }

            lineStart = nextLineStart
        }

        if foundStart != nil {
            throw .shellSyntaxInvalid(stderr: "Unclosed CmdRack managed fence marker in target .zshrc.")
        }

        return foundMatch
    }

    private static func utf8HasSuffix(_ text: String, _ suffix: String) -> Bool {
        let textBytes = text.utf8
        let suffixBytes = suffix.utf8
        guard textBytes.count >= suffixBytes.count else { return false }
        return textBytes.suffix(suffixBytes.count).elementsEqual(suffixBytes)
    }

    private static func fenceSourcesManagedShell(_ fenceBody: String) -> Bool {
        for rawLine in splitLinesPreservingEmpty(fenceBody) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let code = stripInlineComment(trimmed)
            if (code.contains("source ") || code.contains(". ")) && code.contains("cmdrack/shell.zsh") {
                return true
            }
        }
        return false
    }

    private static func ensureTrailingNewline(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        return text.unicodeScalars.last == "\n" ? text : text + "\n"
    }

    // MARK: - Static Zsh Line Parsing & Conflict Detection

    private struct OrderedInitLocation: Comparable {
        let fileRole: ZshStartupFileRole
        let anchorLine: Int
        let sourcedSubLine: Int
        let isConditionalGuard: Bool

        static func < (lhs: OrderedInitLocation, rhs: OrderedInitLocation) -> Bool {
            if lhs.fileRole != rhs.fileRole {
                return lhs.fileRole < rhs.fileRole
            }
            if lhs.anchorLine != rhs.anchorLine {
                return lhs.anchorLine < rhs.anchorLine
            }
            return lhs.sourcedSubLine < rhs.sourcedSubLine
        }
    }

    private struct ParsedExportResult {
        let variable: DiscoveredEnvVariable
        let containsCredential: Bool
    }

    private static func splitLinesPreservingEmpty(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaping = false
        var previousWasWhitespace = true

        for index in line.indices {
            let char = line[index]
            if escaping {
                escaping = false
                previousWasWhitespace = false
                continue
            }
            if !inSingle && char == "\\" {
                escaping = true
                previousWasWhitespace = false
                continue
            }
            if !inDouble && char == "'" {
                inSingle.toggle()
                previousWasWhitespace = false
                continue
            }
            if !inSingle && char == "\"" {
                inDouble.toggle()
                previousWasWhitespace = false
                continue
            }
            if !inSingle && !inDouble && char == "#" && previousWasWhitespace {
                return String(line[..<index]).trimmingCharacters(in: .whitespaces)
            }
            previousWasWhitespace = char.isWhitespace
        }
        return line
    }

    private static func isPathDefinitionLine(_ code: String) -> Bool {
        code.contains(#/\b(?:export\s+)?PATH\+?=/#) || code.contains(#/\bpath\+?=\(/#)
    }

    private static func parseExportStatement(
        _ code: String,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int
    ) -> ParsedExportResult? {
        guard let match = code.firstMatch(of: #/^\s*(?:export|typeset\s+-x)\s+([A-Za-z_][A-Za-z0-9_]*)=(.*)$/#) else {
            return nil
        }
        let name = String(match.output.1)
        let rawValue = String(match.output.2).trimmingCharacters(in: .whitespaces)
        let (rawLiteral, isDynamic) = evaluateStaticShellValue(rawValue)

        let redactedRaw = redactAssignmentValue(name: name, value: rawValue)
        let isSensitiveKey = isSensitiveEnvVarName(name)

        let safeLiteral: String?
        let containsCredential: Bool
        if let rawLiteral {
            let redactedLiteral = redactAssignmentValue(name: name, value: rawLiteral)
            let wasRedacted = redactedLiteral != rawLiteral
            if isSensitiveKey && !rawLiteral.isEmpty {
                safeLiteral = "[REDACTED]"
                containsCredential = true
            } else if wasRedacted {
                safeLiteral = redactedLiteral
                containsCredential = true
            } else {
                safeLiteral = rawLiteral
                containsCredential = isSensitiveKey
            }
        } else {
            safeLiteral = nil
            containsCredential = isSensitiveKey || redactedRaw != rawValue
        }

        let displayRaw =
            if isSensitiveKey && !rawValue.isEmpty && redactedRaw == rawValue {
                "[REDACTED]"
            } else {
                redactedRaw
            }

        let variable = DiscoveredEnvVariable(
            name: name,
            rawValue: displayRaw,
            literalValue: safeLiteral,
            isDynamicExpression: isDynamic,
            filePath: filePath,
            fileRole: fileRole,
            lineNumber: lineNumber
        )
        return ParsedExportResult(variable: variable, containsCredential: containsCredential)
    }

    private static func redactAssignmentValue(name: String, value: String) -> String {
        guard !value.isEmpty else { return "" }
        let combined = "\(name)=\(value)"
        let redacted = CredentialRedactor.redact(combined)
        let prefix = "\(name)="
        if redacted.hasPrefix(prefix) {
            return String(redacted.dropFirst(prefix.count))
        }
        return CredentialRedactor.redact(value)
    }

    private static func isSensitiveEnvVarName(_ name: String) -> Bool {
        let upper = name.uppercased()
        let sensitiveSubstrings = ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "PRIVATE_KEY", "AUTH_KEY"]
        return sensitiveSubstrings.contains { upper.contains($0) }
    }

    private static func evaluateStaticShellValue(_ rawValue: String) -> (literal: String?, isDynamic: Bool) {
        if rawValue.isEmpty {
            return ("", false)
        }

        if rawValue.count >= 2 && rawValue.hasPrefix("'") && rawValue.hasSuffix("'") {
            let inner = String(rawValue.dropFirst().dropLast())
            return (inner, false)
        }

        if rawValue.count >= 2 && rawValue.hasPrefix("\"") && rawValue.hasSuffix("\"") {
            let inner = String(rawValue.dropFirst().dropLast())
            if containsDynamicExpansion(inner) {
                return (nil, true)
            }
            return (inner, false)
        }

        if containsDynamicExpansion(rawValue) {
            return (nil, true)
        }

        return (rawValue, false)
    }

    private static func containsDynamicExpansion(_ value: String) -> Bool {
        value.contains("$(") || value.contains("`") || value.contains(#/\$[A-Za-z_{]/#)
    }

    private static func redactShellPreview(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var result = CredentialRedactor.redact(text)
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*")(?:[^"\\\r\n]|\\.)+(")/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*')[^'\r\n]+(')/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*)(?!\[REDACTED\])(?!["'\r\n])[^\s#;]+/#
        ) { match in
            "\(match.output.1)[REDACTED]"
        }
        return result
    }

    private static func isBrewShellenvLine(_ code: String) -> Bool {
        code.contains(#/\bbrew['"]?\s+shellenv\b/#)
    }

    private static func isConditionalBrewGuardLine(_ code: String) -> Bool {
        code.contains(#/:\$PATH:/#) || code.contains(#/!=\s*\*":[^"]*\/bin:"\*/#)
    }

    private static func isVfoxActivateLine(_ code: String) -> Bool {
        code.contains(#/\bvfox\s+activate\s+zsh\b/#)
    }

    private static func detectConflictingVersionManagers(in code: String) -> [String] {
        let patterns: [(manager: String, regex: Regex<Substring>)] = [
            ("nvm", #/(?:\bNVM_DIR\b|nvm\.sh|\bnvm\s+use\b)/#),
            ("pyenv", #/(?:\bPYENV_ROOT\b|\bpyenv\s+(?:init|virtualenv-init)\b)/#),
            ("conda", #/(?:conda\.sh|\bconda\s+activate\b|__conda_setup|\bconda\s+shell\.zsh\b)/#),
            ("mise", #/(?:\bmise\s+activate\b|\bmise/shims\b)/#),
            ("asdf", #/(?:\bASDF_DIR\b|\bASDF_DATA_DIR\b|asdf\.sh|asdf/shims)/#),
            ("sdkman", #/(?:\bSDKMAN_DIR\b|sdkman-init\.sh)/#),
            ("rbenv", #/(?:\bRBENV_ROOT\b|\brbenv\s+init\b)/#),
            ("jenv", #/(?:\bJENV_ROOT\b|\bjenv\s+init\b)/#),
            ("fnm", #/(?:\bFNM_DIR\b|\bfnm\s+env\b)/#),
            ("volta", #/(?:\bVOLTA_HOME\b|volta/bin)/#),
        ]

        var matched: [String] = []
        for (manager, regex) in patterns where code.contains(regex) {
            matched.append(manager)
        }
        return matched
    }

    private static func evaluateInitOrder(
        brewLocations: [OrderedInitLocation],
        vfoxLocations: [OrderedInitLocation]
    ) -> ShellInitOrderStatus {
        guard let firstVfox = vfoxLocations.min() else {
            return brewLocations.isEmpty ? .bothMissing : .missingVfox
        }
        guard !brewLocations.isEmpty else {
            return .missingBrew
        }
        let hasBrewBeforeVfox = brewLocations.contains { $0 < firstVfox }
        let unguardedBrewAfterVfox = brewLocations.contains { brewRef in
            !brewRef.isConditionalGuard && brewRef > firstVfox
        }
        return (hasBrewBeforeVfox && !unguardedBrewAfterVfox) ? .optimal : .outOfOrder
    }

    private static func buildDiagnosticSummary(
        initOrderStatus: ShellInitOrderStatus,
        conflicts: [ShellVersionManagerConflict],
        dynamicExportNames: [String],
        hasManagedFence: Bool
    ) -> String {
        var parts: [String] = []
        switch initOrderStatus {
        case .optimal:
            parts.append("Init order OK: brew shellenv runs before vfox activate zsh.")
        case .outOfOrder:
            parts.append("Out-of-order init: brew shellenv runs after vfox activate zsh and may shadow vfox shims.")
        case .missingBrew:
            parts.append("Missing brew shellenv in Zsh startup chain.")
        case .missingVfox:
            parts.append("Missing vfox activate zsh in Zsh startup chain.")
        case .bothMissing:
            parts.append("Neither brew shellenv nor vfox activate zsh was found in Zsh startup files.")
        }

        if !conflicts.isEmpty {
            let managers = Array(Set(conflicts.map(\.manager))).sorted().joined(separator: ", ")
            parts.append("Conflicting version managers detected (\(conflicts.count) lines): \(managers).")
        }
        if !dynamicExportNames.isEmpty {
            parts.append("Dynamic exports requiring confirmation: \(dynamicExportNames.joined(separator: ", ")).")
        }
        parts.append(hasManagedFence ? "CmdRack managed fence is active." : "CmdRack managed fence is not installed.")
        return parts.joined(separator: " ")
    }
}

// MARK: - Per-Path Async FIFO Serializer

private actor ShellAsyncFIFOLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    nonisolated func withLock<T: Sendable>(
        _ operation: @Sendable () async throws(RackError) -> T
    ) async throws(RackError) -> T {
        await acquire()
        do throws(RackError) {
            let value = try await operation()
            await release()
            return value
        } catch {
            await release()
            throw error
        }
    }

    private func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

private final class ShellPathAsyncSerializerTable: Sendable {
    private let locks = Mutex<[String: ShellAsyncFIFOLock]>([:])

    func withLock<T: Sendable>(
        for url: URL,
        operation: @Sendable () async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let key = canonicalKey(for: url)
        let lock = locks.withLock { table -> ShellAsyncFIFOLock in
            if let existing = table[key] {
                return existing
            }
            let created = ShellAsyncFIFOLock()
            table[key] = created
            return created
        }
        return try await lock.withLock(operation)
    }

    private func canonicalKey(for url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}

// MARK: - Internal Unified Diff Builder (Shared across RackCore Services)

internal enum UnifiedDiffBuilder: Sendable {
    private struct DiffLine: Equatable {
        let text: String
        let hasNewline: Bool
    }

    private enum DiffEdit {
        case context(DiffLine)
        case removed(DiffLine)
        case added(DiffLine)
    }

    static func makeUnifiedDiff(oldText: String, newText: String, fileName: String) -> String {
        guard oldText != newText else { return "" }

        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)
        let edits = computeLineEdits(oldLines: oldLines, newLines: newLines)

        var output: [String] = [
            "--- a/\(fileName)",
            "+++ b/\(fileName)",
            "@@ -1,\(oldLines.count) +1,\(newLines.count) @@",
        ]

        for edit in edits {
            switch edit {
            case let .context(line):
                output.append(" \(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            case let .removed(line):
                output.append("-\(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            case let .added(line):
                output.append("+\(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            }
        }
        return output.joined(separator: "\n") + "\n"
    }

    private static func splitLines(_ text: String) -> [DiffLine] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let endsWithNewline = normalized.hasSuffix("\n")
        var rawLines = normalized.components(separatedBy: "\n")
        if endsWithNewline {
            rawLines.removeLast()
        }
        return rawLines.enumerated().map { idx, line in
            let isLast = idx == rawLines.count - 1
            return DiffLine(text: line, hasNewline: !isLast || endsWithNewline)
        }
    }

    private static func computeLineEdits(oldLines: [DiffLine], newLines: [DiffLine]) -> [DiffEdit] {
        let oldCount = oldLines.count
        let newCount = newLines.count

        // Fast path for huge files to prevent quadratic memory blowup.
        if oldCount * newCount > 250_000 {
            return oldLines.map(DiffEdit.removed) + newLines.map(DiffEdit.added)
        }

        var lcs = Array(repeating: Array(repeating: 0, count: newCount + 1), count: oldCount + 1)
        if oldCount > 0 && newCount > 0 {
            for i in stride(from: oldCount - 1, through: 0, by: -1) {
                for j in stride(from: newCount - 1, through: 0, by: -1) {
                    if oldLines[i] == newLines[j] {
                        lcs[i][j] = lcs[i + 1][j + 1] + 1
                    } else {
                        lcs[i][j] = max(lcs[i + 1][j], lcs[i][j + 1])
                    }
                }
            }
        }

        var edits: [DiffEdit] = []
        var i = 0
        var j = 0
        while i < oldCount && j < newCount {
            if oldLines[i] == newLines[j] {
                edits.append(.context(oldLines[i]))
                i += 1
                j += 1
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                edits.append(.removed(oldLines[i]))
                i += 1
            } else {
                edits.append(.added(newLines[j]))
                j += 1
            }
        }
        while i < oldCount {
            edits.append(.removed(oldLines[i]))
            i += 1
        }
        while j < newCount {
            edits.append(.added(newLines[j]))
            j += 1
        }
        return edits
    }
}

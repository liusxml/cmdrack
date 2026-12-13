public import Foundation
import Synchronization

// MARK: - AI Client Integration Models

public enum AIClientKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case claudeDesktop = "claude_desktop"
    case cursor
    case claudeCode = "claude_code"
    case codex
    case windsurf

    public var displayName: String {
        switch self {
        case .claudeDesktop:
            "Claude Desktop"
        case .cursor:
            "Cursor"
        case .claudeCode:
            "Claude Code"
        case .codex:
            "Codex CLI"
        case .windsurf:
            "Windsurf"
        }
    }
}

public enum AIClientSnippetFormat: String, Codable, Sendable, Equatable {
    case json
    case toml
    case shellCommand = "shell_command"
}

public struct AIClientIntegrationSnippet: Sendable, Equatable {
    public let client: AIClientKind
    public let format: AIClientSnippetFormat
    public let title: String
    public let snippet: String
    public let cliCommand: String?
    public let suggestedConfigDirectoryURL: URL
    public let suggestedConfigFileURL: URL?
    public let supportsAutomaticMerge: Bool

    public init(
        client: AIClientKind,
        format: AIClientSnippetFormat,
        title: String,
        snippet: String,
        cliCommand: String? = nil,
        suggestedConfigDirectoryURL: URL,
        suggestedConfigFileURL: URL? = nil,
        supportsAutomaticMerge: Bool
    ) {
        self.client = client
        self.format = format
        self.title = title
        self.snippet = snippet
        self.cliCommand = cliCommand
        self.suggestedConfigDirectoryURL = suggestedConfigDirectoryURL
        self.suggestedConfigFileURL = suggestedConfigFileURL
        self.supportsAutomaticMerge = supportsAutomaticMerge
    }
}

// MARK: - Configuration Health Audit & Overlap Risk

public enum RegisteredConfigHealth: String, Codable, Sendable, Equatable {
    case healthy
    case notConfigured = "not_configured"
    case missingBinary = "missing_binary"
    case unsupportedInstallLocation = "unsupported_install_location"
    case staleBundlePath = "stale_bundle_path"
    case unparseableConfig = "unparseable_config"
}

public struct RegisteredClientAuditEntry: Codable, Sendable, Equatable {
    public let client: AIClientKind
    public let configPath: String
    public let registeredCommandPath: String?
    public let health: RegisteredConfigHealth
    public let detail: String

    public init(
        client: AIClientKind,
        configPath: String,
        registeredCommandPath: String?,
        health: RegisteredConfigHealth,
        detail: String
    ) {
        self.client = client
        self.configPath = configPath
        self.registeredCommandPath = registeredCommandPath
        self.health = health
        self.detail = detail
    }
}

public struct BrewMCPOverlapFinding: Codable, Sendable, Equatable {
    public let client: AIClientKind
    public let configPath: String
    public let serverName: String

    public init(client: AIClientKind, configPath: String, serverName: String) {
        self.client = client
        self.configPath = configPath
        self.serverName = serverName
    }
}

public struct AIClientAuditReport: Codable, Sendable, Equatable {
    public let entries: [RegisteredClientAuditEntry]
    public let brewMCPOverlaps: [BrewMCPOverlapFinding]

    public var hasBrewMCPOverlapRisk: Bool {
        !brewMCPOverlaps.isEmpty
    }

    public init(
        entries: [RegisteredClientAuditEntry],
        brewMCPOverlaps: [BrewMCPOverlapFinding]
    ) {
        self.entries = entries
        self.brewMCPOverlaps = brewMCPOverlaps
    }
}

// MARK: - Claude Desktop Lossless Merge Outcomes

public enum ClaudeDesktopDegradationReason: String, Codable, Sendable, Equatable {
    case jsoncCommentsDetected = "jsonc_comments_detected"
    case malformedJSON = "malformed_json"
    case nonObjectRoot = "non_object_root"
    case invalidMCPServersNode = "invalid_mcp_servers_node"
}

public enum ClaudeDesktopConfigPreview: Sendable, Equatable {
    case ready(TextChangePreview)
    case degradedToSnippet(
        reason: ClaudeDesktopDegradationReason,
        snippet: AIClientIntegrationSnippet,
        configURL: URL
    )
}

public enum ClaudeDesktopConfigApplyResult: Sendable, Equatable {
    case applied(configURL: URL, backupURL: URL?, unifiedDiff: String, changed: Bool)
    case degradedToSnippet(
        reason: ClaudeDesktopDegradationReason,
        snippet: AIClientIntegrationSnippet,
        configURL: URL
    )
}

// MARK: - CLI Symlink Models

public enum CLISymlinkLocationState: Sendable, Equatable {
    case notPresent
    case managedSymlink(targetPath: String, isTargetExecutable: Bool, matchesExpectedBundle: Bool?)
    case unrelatedSymlink(targetPath: String)
    case unrelatedFile
}

public struct CLISymlinkStatus: Sendable, Equatable {
    public let primaryURL: URL
    public let primaryState: CLISymlinkLocationState
    public let fallbackURL: URL
    public let fallbackState: CLISymlinkLocationState

    public var activeManagedSymlinkURL: URL? {
        if case .managedSymlink = primaryState {
            return primaryURL
        }
        if case .managedSymlink = fallbackState {
            return fallbackURL
        }
        return nil
    }

    public init(
        primaryURL: URL,
        primaryState: CLISymlinkLocationState,
        fallbackURL: URL,
        fallbackState: CLISymlinkLocationState
    ) {
        self.primaryURL = primaryURL
        self.primaryState = primaryState
        self.fallbackURL = fallbackURL
        self.fallbackState = fallbackState
    }
}

public struct CLISymlinkInstallResult: Sendable, Equatable {
    public let symlinkURL: URL
    public let targetURL: URL
    public let usedFallbackLocation: Bool

    public init(symlinkURL: URL, targetURL: URL, usedFallbackLocation: Bool) {
        self.symlinkURL = symlinkURL
        self.targetURL = targetURL
        self.usedFallbackLocation = usedFallbackLocation
    }
}

// MARK: - AIClientConfigAdapter

/// Manages host app bundle install-location checks, Coding Agent `SKILL.md` and MCP snippet
/// generation, lossless standard-JSON Claude Desktop registration/removal with JSONC degradation,
/// external configuration path & `brew mcp-server` overlap auditing, and safe `cmdrack` CLI symlinks.
public struct AIClientConfigAdapter: Sendable {
    public static let mcpServerKey = "cmdrack"
    public static let mcpServerArguments = ["mcp-server"]

    private static let pathLocks = ConfigPathLockTable()

    public let paths: AppPaths

    public init(paths: AppPaths = .live()) {
        self.paths = paths
    }

    // MARK: - 1. Host App Bundle Validation

    /// Resolves a host `.app` bundle root (from either the `.app` URL itself or an embedded
    /// `.../Contents/Helpers/cmdrack` / `.../Contents/MacOS/CmdRack` executable URL) and verifies it
    /// resides under `/Applications/` or `~/Applications/`.
    public func validateHostAppBundleURL(from executableOrBundleURL: URL) throws(RackError) -> URL {
        let resolvedBundle: URL
        if executableOrBundleURL.pathExtension == "app" {
            resolvedBundle = executableOrBundleURL.resolvingSymlinksInPath().standardizedFileURL
        } else if let derived = AppPaths.resolveHostAppBundleURL(from: executableOrBundleURL) {
            resolvedBundle = derived
        } else {
            throw .invalidAppInstallLocation(currentPath: executableOrBundleURL.path)
        }

        guard paths.isSupportedAppInstallLocation(resolvedBundle) else {
            throw .invalidAppInstallLocation(currentPath: resolvedBundle.path)
        }
        return resolvedBundle
    }

    /// Returns `<AppBundle>/Contents/Helpers/cmdrack`.
    public static func embeddedCLIURL(forAppBundleURL appBundleURL: URL) -> URL {
        AppPaths.embeddedCLIExecutableURL(inAppBundle: appBundleURL)
    }

    // MARK: - 2. Coding Agent SKILL.md & Copyable Client Snippets

    /// Generates a concise ~30-line Coding Agent `SKILL.md` targeting read-only `cmdrack --json`
    /// workflows without requiring persistent MCP tool schemas.
    public func exportSkillMarkdown(cliCommand: String = "cmdrack") -> String {
        let trimmed = cliCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = trimmed.isEmpty ? "cmdrack" : trimmed
        return """
            ---
            name: cmdrack
            description: Read-only Apple Silicon macOS environment inspection, Homebrew/vfox search, and GUI-reviewed action planning via `\(cmd) --json`.
            ---

            # CmdRack CLI Skill

            Use `\(cmd)` for low-noise, read-only macOS package and SDK workflows without loading persistent MCP tool schemas.

            ## Ownership Rules
            - `vfox` owns language runtimes (`nodejs`, `python`, `java`, `golang`, `rust`, `bun`, `maven`, `gradle`, `ruby`, `php`, `zig`, `elixir`, `dotnet`).
            - Homebrew owns CLI tools and macOS GUI apps (Casks). Never recommend `brew install` for a runtime owned by `vfox`.
            - Never execute `sudo` or mutate `/opt/homebrew`, `~/.zshrc`, or `~/.vfox` directly from an agent shell.

            ## Commands
            - Inspect versions, doctors, Zsh order, and cache freshness:
              `\(cmd) status --json`
            - Search local Homebrew catalog and check runtime ownership (`owner: "vfox" | "brew"`):
              `\(cmd) search <query> --json`
            - Generate a pure-intent action plan for human review in CmdRack.app:
              `\(cmd) plan --action <install|upgrade|uninstall|switch-sdk> --target <pkg> [--project <path>] --json`

            ## Response & Handoff Contract
            - Always parse the JSON envelope (`ok`, `stale`, `catalog_ready`, `degraded`, `truncated`, `data`, `error`).
            - If `degraded` or `stale` is `true`, note that local cache data may be outdated and ask the user to refresh in CmdRack.app.
            - After `\(cmd) plan`, present the returned `cmdrack://review-plan/<plan_id>` deep link and suggested CLI command to the user.
            - Plans are single-use, expire in 30 minutes, and re-run live `--dry-run` checks inside CmdRack.app before any change is applied.
            """ + "\n"
    }

    /// Generates a validated, copy-ready MCP configuration snippet or CLI setup command for `client`.
    public func generateClientSnippet(
        for client: AIClientKind,
        appBundleURL: URL
    ) throws(RackError) -> AIClientIntegrationSnippet {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        return makeClientSnippet(for: client, cliPath: Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path)
    }

    /// Generates snippets for every supported AI client.
    public func generateAllClientSnippets(appBundleURL: URL) throws(RackError) -> [AIClientIntegrationSnippet] {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliPath = Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path
        return AIClientKind.allCases.map { makeClientSnippet(for: $0, cliPath: cliPath) }
    }

    // MARK: - 3. Claude Desktop Lossless Standard-JSON Manager

    /// Previews registering `mcpServers.cmdrack` in `paths.claudeDesktopConfigURL`.
    /// Degrades cleanly to copy-snippet guidance when the existing file contains JSONC comments or invalid JSON.
    public func previewClaudeDesktopRegistration(
        appBundleURL: URL
    ) throws(RackError) -> ClaudeDesktopConfigPreview {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliPath = Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path
        return try prepareClaudeDesktopMutation(cliPathToRegister: cliPath)
    }

    /// Previews removing `mcpServers.cmdrack` from `paths.claudeDesktopConfigURL` while preserving all other keys.
    public func previewClaudeDesktopRemoval() throws(RackError) -> ClaudeDesktopConfigPreview {
        try prepareClaudeDesktopMutation(cliPathToRegister: nil)
    }

    /// Losslessly merges `mcpServers.cmdrack` into `paths.claudeDesktopConfigURL` after verifying
    /// the embedded helper binary is executable, backing up the existing file, and validating strict
    /// RFC 8259 JSON. Degrades cleanly without mutating disk if JSONC comments or invalid JSON/UTF-8
    /// are detected.
    public func registerClaudeDesktop(
        appBundleURL: URL,
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        try registerClaudeDesktop(
            appBundleURL: appBundleURL,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: nil
        )
    }

    internal func registerClaudeDesktop(
        appBundleURL: URL,
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date(),
        onBeforeCommitForTesting: (() -> Void)?
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliURL = Self.embeddedCLIURL(forAppBundleURL: validatedBundle)
        try Self.verifyExecutableHelper(at: cliURL)
        return try applyClaudeDesktopMutation(
            cliPathToRegister: cliURL.path,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: onBeforeCommitForTesting
        )
    }

    /// Removes `mcpServers.cmdrack` from `paths.claudeDesktopConfigURL` preserving all other keys
    /// and backing up the previous file first.
    public func unregisterClaudeDesktop(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        try applyClaudeDesktopMutation(
            cliPathToRegister: nil,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: nil
        )
    }

    // MARK: - 4. Registered Config Audit & `brew mcp-server` Overlap Detection

    /// Read-only audit across known AI client config files (and optional additional files)
    /// checking registered `cmdrack` binary path health and `brew mcp-server` overlap risk.
    public func auditRegisteredConfigurations(
        expectedAppBundleURL: URL? = nil,
        additionalTargets: [(client: AIClientKind, url: URL)] = []
    ) -> AIClientAuditReport {
        var targets: [(AIClientKind, URL)] = [
            (.claudeDesktop, paths.claudeDesktopConfigURL),
            (.cursor, cursorConfigURL),
            (.claudeCode, claudeCodeConfigURL),
            (.windsurf, windsurfConfigURL),
            (.codex, codexConfigURL),
        ]
        targets.append(contentsOf: additionalTargets)

        let expectedCLIPath = expectedAppBundleURL.map {
            Self.embeddedCLIURL(forAppBundleURL: $0.resolvingSymlinksInPath().standardizedFileURL).path
        }

        var entries: [RegisteredClientAuditEntry] = []
        var overlaps: [BrewMCPOverlapFinding] = []
        var visitedPaths: Set<String> = []

        for (client, url) in targets {
            let normalizedPath = url.standardizedFileURL.path
            guard visitedPaths.insert(normalizedPath).inserted else { continue }
            guard FileManager.default.fileExists(atPath: normalizedPath) else { continue }

            guard let rawData = try? Data(contentsOf: url) else {
                entries.append(
                    RegisteredClientAuditEntry(
                        client: client,
                        configPath: normalizedPath,
                        registeredCommandPath: nil,
                        health: .unparseableConfig,
                        detail: "Unable to read configuration file."
                    )
                )
                continue
            }

            if client == .codex || url.pathExtension.lowercased() == "toml" {
                guard let text = String(data: rawData, encoding: .utf8) else {
                    entries.append(
                        RegisteredClientAuditEntry(
                            client: client,
                            configPath: normalizedPath,
                            registeredCommandPath: nil,
                            health: .unparseableConfig,
                            detail: "Configuration file is not valid UTF-8."
                        )
                    )
                    continue
                }
                let (entry, foundOverlaps) = auditTOMLConfig(
                    text: text,
                    client: client,
                    configPath: normalizedPath,
                    expectedCLIPath: expectedCLIPath
                )
                entries.append(entry)
                overlaps.append(contentsOf: foundOverlaps)
            } else {
                let (entry, foundOverlaps) = auditJSONConfig(
                    data: rawData,
                    client: client,
                    configPath: normalizedPath,
                    expectedCLIPath: expectedCLIPath
                )
                entries.append(entry)
                overlaps.append(contentsOf: foundOverlaps)
            }
        }

        return AIClientAuditReport(entries: entries, brewMCPOverlaps: overlaps)
    }

    // MARK: - 5. Safe `cmdrack` CLI Symlink Management

    public var primaryCLISymlinkURL: URL {
        paths.homebrewPrefixURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: false)
    }

    public var fallbackCLISymlinkURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: false)
    }

    /// Inspects both `/opt/homebrew/bin/cmdrack` and `~/.local/bin/cmdrack` without modifying disk.
    public func cliSymlinkStatus(expectedAppBundleURL: URL? = nil) -> CLISymlinkStatus {
        let expectedCLIPath = expectedAppBundleURL.map {
            Self.embeddedCLIURL(forAppBundleURL: $0.resolvingSymlinksInPath().standardizedFileURL).path
        }
        return CLISymlinkStatus(
            primaryURL: primaryCLISymlinkURL,
            primaryState: Self.inspectSymlinkLocation(at: primaryCLISymlinkURL, expectedCLIPath: expectedCLIPath),
            fallbackURL: fallbackCLISymlinkURL,
            fallbackState: Self.inspectSymlinkLocation(at: fallbackCLISymlinkURL, expectedCLIPath: expectedCLIPath)
        )
    }

    /// Installs or updates the `cmdrack` CLI symlink in `<homebrewPrefix>/bin/cmdrack`, falling back
    /// to `~/.local/bin/cmdrack` if the Homebrew `bin/` directory is not writable. Never clobbers an
    /// unrelated non-CmdRack binary or symlink.
    @discardableResult
    public func installCLISymlink(appBundleURL: URL) throws(RackError) -> CLISymlinkInstallResult {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliTargetURL = Self.embeddedCLIURL(forAppBundleURL: validatedBundle)
        try Self.verifyExecutableHelper(at: cliTargetURL)

        switch tryPlaceManagedSymlink(at: primaryCLISymlinkURL, pointingTo: cliTargetURL) {
        case .installed:
            return CLISymlinkInstallResult(
                symlinkURL: primaryCLISymlinkURL,
                targetURL: cliTargetURL,
                usedFallbackLocation: false
            )
        case .unrelatedConflict:
            throw .ioError(
                path: primaryCLISymlinkURL.path,
                detail: "Refusing to overwrite unrelated non-CmdRack file or symlink at \(primaryCLISymlinkURL.path)."
            )
        case .notWritable:
            break
        case let .failed(detail):
            throw .ioError(path: primaryCLISymlinkURL.path, detail: detail)
        }

        // Prefix bin/ is not writable: fall back to ~/.local/bin/cmdrack.
        switch tryPlaceManagedSymlink(at: fallbackCLISymlinkURL, pointingTo: cliTargetURL) {
        case .installed:
            return CLISymlinkInstallResult(
                symlinkURL: fallbackCLISymlinkURL,
                targetURL: cliTargetURL,
                usedFallbackLocation: true
            )
        case .unrelatedConflict:
            throw .ioError(
                path: fallbackCLISymlinkURL.path,
                detail: "Refusing to overwrite unrelated non-CmdRack file or symlink at \(fallbackCLISymlinkURL.path)."
            )
        case .notWritable:
            throw .ioError(
                path: fallbackCLISymlinkURL.path,
                detail:
                    "Neither \(primaryCLISymlinkURL.deletingLastPathComponent().path) nor \(fallbackCLISymlinkURL.deletingLastPathComponent().path) is writable."
            )
        case let .failed(detail):
            throw .ioError(path: fallbackCLISymlinkURL.path, detail: detail)
        }
    }

    /// Safely removes only CmdRack-managed CLI symlinks at primary and fallback locations using
    /// non-recursive identity-verified `unlink(2)`, leaving any unrelated binaries untouched.
    @discardableResult
    public func removeCLISymlink() throws(RackError) -> [URL] {
        var removed: [URL] = []
        for candidateURL in [primaryCLISymlinkURL, fallbackCLISymlinkURL] {
            let unlinked = try Self.pathLocks.withLock(for: candidateURL) { () throws(RackError) -> Bool in
                guard let identity = Self.verifiedManagedSymlinkIdentity(at: candidateURL) else {
                    return false
                }
                return try UnsafeDarwinBridge.unlinkSymlinkIfMatching(
                    atPath: candidateURL.path,
                    expected: identity
                )
            }
            if unlinked {
                removed.append(candidateURL)
            }
        }
        return removed
    }

    // MARK: - Static JSONC Detection & Symlink Classification Helpers

    /// Returns `true` when `text` contains JSONC single-line (`//`) or block (`/*`) comments
    /// outside of double-quoted JSON string literals.
    public static func containsJSONCComments(_ text: String) -> Bool {
        var inString = false
        var escaping = false
        let chars = Array(text)
        var index = 0

        while index < chars.count {
            let char = chars[index]
            if inString {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }

            if char == "\"" {
                inString = true
                index += 1
                continue
            }

            if char == "/", index + 1 < chars.count {
                let next = chars[index + 1]
                if next == "/" || next == "*" {
                    return true
                }
            }
            index += 1
        }
        return false
    }

    /// Returns `true` only if `targetPath` points to an embedded `*.app/Contents/Helpers/cmdrack`
    /// (or legacy `*.app/Contents/MacOS/cmdrack`) binary.
    public static func isCmdRackManagedSymlinkTarget(_ targetPath: String) -> Bool {
        let targetURL = URL(fileURLWithPath: targetPath).standardizedFileURL
        guard targetURL.lastPathComponent == "cmdrack" else {
            return false
        }
        return AppPaths.resolveHostAppBundleURL(from: targetURL) != nil
    }

    // MARK: - Private Helpers

    private var cursorConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".cursor", isDirectory: true)
            .appendingPathComponent("mcp.json", isDirectory: false)
    }

    private var claudeCodeConfigURL: URL {
        paths.homeDirectoryURL.appendingPathComponent(".claude.json", isDirectory: false)
    }

    private var codexConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    private var windsurfConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".codeium", isDirectory: true)
            .appendingPathComponent("windsurf", isDirectory: true)
            .appendingPathComponent("mcp_config.json", isDirectory: false)
    }

    private func makeClientSnippet(for client: AIClientKind, cliPath: String) -> AIClientIntegrationSnippet {
        let jsonSnippet = Self.renderStandardMCPJSONSnippet(cliPath: cliPath)
        switch client {
        case .claudeDesktop:
            return AIClientIntegrationSnippet(
                client: .claudeDesktop,
                format: .json,
                title: "Claude Desktop MCP Configuration",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: paths.claudeDesktopConfigURL,
                supportsAutomaticMerge: true
            )
        case .cursor:
            return AIClientIntegrationSnippet(
                client: .cursor,
                format: .json,
                title: "Cursor MCP Configuration (~/.cursor/mcp.json)",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: cursorConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: cursorConfigURL,
                supportsAutomaticMerge: false
            )
        case .claudeCode:
            let command =
                "claude mcp add --transport stdio \(Self.mcpServerKey) -- "
                + "\(ShellConfigStore.posixSingleQuoted(cliPath)) mcp-server"
            return AIClientIntegrationSnippet(
                client: .claudeCode,
                format: .shellCommand,
                title: "Claude Code CLI Command",
                snippet: command,
                cliCommand: command,
                suggestedConfigDirectoryURL: paths.homeDirectoryURL,
                suggestedConfigFileURL: claudeCodeConfigURL,
                supportsAutomaticMerge: false
            )
        case .codex:
            let escapedTOMLPath =
                cliPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let toml = """
                [mcp_servers.\(Self.mcpServerKey)]
                command = "\(escapedTOMLPath)"
                args = ["mcp-server"]
                """
            return AIClientIntegrationSnippet(
                client: .codex,
                format: .toml,
                title: "Codex CLI Configuration (~/.codex/config.toml)",
                snippet: toml,
                suggestedConfigDirectoryURL: codexConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: codexConfigURL,
                supportsAutomaticMerge: false
            )
        case .windsurf:
            return AIClientIntegrationSnippet(
                client: .windsurf,
                format: .json,
                title: "Windsurf MCP Configuration (~/.codeium/windsurf/mcp_config.json)",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: windsurfConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: windsurfConfigURL,
                supportsAutomaticMerge: false
            )
        }
    }

    private static func renderStandardMCPJSONSnippet(cliPath: String) -> String {
        let payload: [String: Any] = [
            "mcpServers": [
                mcpServerKey: [
                    "command": cliPath,
                    "args": mcpServerArguments,
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) {
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        return ""
    }

    private func prepareClaudeDesktopMutation(
        cliPathToRegister: String?
    ) throws(RackError) -> ClaudeDesktopConfigPreview {
        try prepareClaudeDesktopMutationWithSnapshot(
            at: paths.claudeDesktopConfigURL,
            cliPathToRegister: cliPathToRegister
        ).preview
    }

    private func makeClaudeDesktopRemovalGuidance(configURL: URL) -> AIClientIntegrationSnippet {
        AIClientIntegrationSnippet(
            client: .claudeDesktop,
            format: .json,
            title: "Manual Claude Desktop Removal Guidance",
            snippet:
                #"Remove only the "cmdrack" entry under "mcpServers" in claude_desktop_config.json while preserving all other MCP servers and settings."#,
            suggestedConfigDirectoryURL: configURL.deletingLastPathComponent(),
            suggestedConfigFileURL: configURL,
            supportsAutomaticMerge: false
        )
    }

    private func prepareClaudeDesktopMutationWithSnapshot(
        at readURL: URL,
        cliPathToRegister: String?
    ) throws(RackError) -> (preview: ClaudeDesktopConfigPreview, snapshotData: Data?) {
        let configURL = paths.claudeDesktopConfigURL
        let degradationSnippet: AIClientIntegrationSnippet =
            if let cliPathToRegister {
                makeClientSnippet(for: .claudeDesktop, cliPath: cliPathToRegister)
            } else {
                makeClaudeDesktopRemovalGuidance(configURL: configURL)
            }

        let snapshotData: Data?
        let existingText: String
        if FileManager.default.fileExists(atPath: readURL.path) {
            let data: Data
            do {
                data = try Data(contentsOf: readURL)
            } catch {
                throw .ioError(path: readURL.path, detail: error.localizedDescription)
            }
            snapshotData = data
            guard let strictText = String(data: data, encoding: .utf8) else {
                return (
                    .degradedToSnippet(
                        reason: .malformedJSON,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            existingText = strictText
        } else {
            snapshotData = nil
            existingText = ""
        }

        let trimmedExisting = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
        var rootObject: [String: Any]

        if trimmedExisting.isEmpty {
            rootObject = [:]
        } else {
            if Self.containsJSONCComments(existingText) {
                return (
                    .degradedToSnippet(
                        reason: .jsoncCommentsDetected,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }

            let parsedObject: Any
            do {
                parsedObject = try JSONSerialization.jsonObject(with: Data(existingText.utf8), options: [])
            } catch {
                return (
                    .degradedToSnippet(
                        reason: .malformedJSON,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }

            guard let dict = parsedObject as? [String: Any] else {
                return (
                    .degradedToSnippet(
                        reason: .nonObjectRoot,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            rootObject = dict
        }

        var mcpServers: [String: Any]
        if let existingServers = rootObject["mcpServers"] {
            guard let serversDict = existingServers as? [String: Any] else {
                return (
                    .degradedToSnippet(
                        reason: .invalidMCPServersNode,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            mcpServers = serversDict
        } else {
            mcpServers = [:]
        }

        let proposedText: String
        if let cliPathToRegister {
            mcpServers[Self.mcpServerKey] = [
                "command": cliPathToRegister,
                "args": Self.mcpServerArguments,
            ]
            rootObject["mcpServers"] = mcpServers
            proposedText = try Self.encodeStandardJSONObject(rootObject)
        } else {
            guard mcpServers[Self.mcpServerKey] != nil else {
                return (
                    .ready(
                        TextChangePreview(
                            targetPath: configURL.path,
                            previousContent: existingText,
                            proposedContent: existingText,
                            unifiedDiff: "",
                            hasChanges: false
                        )
                    ),
                    snapshotData
                )
            }
            mcpServers.removeValue(forKey: Self.mcpServerKey)
            rootObject["mcpServers"] = mcpServers
            proposedText = try Self.encodeStandardJSONObject(rootObject)
        }

        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: existingText,
            newText: proposedText,
            fileName: configURL.lastPathComponent
        )
        return (
            .ready(
                TextChangePreview(
                    targetPath: configURL.path,
                    previousContent: existingText,
                    proposedContent: proposedText,
                    unifiedDiff: diff,
                    hasChanges: existingText != proposedText
                )
            ),
            snapshotData
        )
    }

    private func applyClaudeDesktopMutation(
        cliPathToRegister: String?,
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String?,
        now: Date,
        onBeforeCommitForTesting: (() -> Void)?
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        let configuredURL = paths.claudeDesktopConfigURL

        return try Self.pathLocks.withLock(for: configuredURL) {
            () throws(RackError) -> ClaudeDesktopConfigApplyResult in
            let writeURL = try ShellConfigStore.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            let prepared = try prepareClaudeDesktopMutationWithSnapshot(
                at: writeURL,
                cliPathToRegister: cliPathToRegister
            )
            switch prepared.preview {
            case let .degradedToSnippet(reason, snippet, configURL):
                return .degradedToSnippet(reason: reason, snippet: snippet, configURL: configURL)
            case let .ready(change):
                guard change.hasChanges else {
                    return .applied(configURL: writeURL, backupURL: nil, unifiedDiff: "", changed: false)
                }

                onBeforeCommitForTesting?()

                // Re-verify symlink target and live bytes right before backup & atomic commit so
                // concurrent symlink retargeting or external edits are never silently overwritten.
                let liveWriteURL = try ShellConfigStore.resolveAuthorizedConfigWriteURL(
                    configuredURL: configuredURL,
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                    expectedSymlinkTarget: expectedSymlinkTarget
                )
                guard liveWriteURL == writeURL else {
                    let currentDestination =
                        (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path))
                        ?? liveWriteURL.path
                    throw .configSymlinkDetected(path: configuredURL.path, target: currentDestination)
                }
                let liveData = try Self.readOptionalFileBytes(at: writeURL)
                guard liveData == prepared.snapshotData else {
                    throw .ioError(
                        path: writeURL.path,
                        detail: "Claude Desktop configuration changed concurrently before commit; retry safely."
                    )
                }

                let parentDir = writeURL.deletingLastPathComponent()
                do {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                } catch {
                    throw .ioError(path: parentDir.path, detail: error.localizedDescription)
                }

                let backupURL: URL?
                if let snapshotBytes = prepared.snapshotData {
                    backupURL = try createBackup(
                        contents: snapshotBytes,
                        filename: configuredURL.lastPathComponent,
                        now: now
                    )
                } else {
                    backupURL = nil
                }

                try UnsafeDarwinBridge.createSecureFileAtomically(
                    atPath: writeURL.path,
                    permissions: 0o600,
                    contents: Data(change.proposedContent.utf8)
                )
                return .applied(
                    configURL: writeURL,
                    backupURL: backupURL,
                    unifiedDiff: change.unifiedDiff,
                    changed: true
                )
            }
        }
    }

    private static func readOptionalFileBytes(at url: URL) throws(RackError) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private static func verifyExecutableHelper(at cliURL: URL) throws(RackError) {
        let resolvedURL = cliURL.resolvingSymlinksInPath().standardizedFileURL
        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        guard isRegular && FileManager.default.isExecutableFile(atPath: resolvedURL.path) else {
            throw .ioError(
                path: cliURL.path,
                detail: "Embedded cmdrack helper binary does not exist or is not executable."
            )
        }
    }

    private static func encodeStandardJSONObject(_ object: [String: Any]) throws(RackError) -> String {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            return String(decoding: data, as: UTF8.self) + "\n"
        } catch {
            throw .jsonDecodeFailed(source: "claude_desktop_config.json", detail: error.localizedDescription)
        }
    }

    private func createBackup(contents data: Data, filename: String, now: Date) throws(RackError) -> URL {
        let stamp = ShellConfigStore.makeBackupTimestamp(from: now)
        let backupFolder = paths.backupsDirURL.appendingPathComponent(stamp, isDirectory: true)
        try ensureSecureDirectory(at: paths.backupsDirURL)
        try ensureSecureDirectory(at: backupFolder)

        return try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: backupFolder,
            preferredFilename: filename,
            permissions: 0o600,
            contents: data
        )
    }

    private func ensureSecureDirectory(at url: URL) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let dest = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: dest)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: url.path)
    }

    // MARK: - Audit Helpers

    private func auditJSONConfig(
        data: Data,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> (RegisteredClientAuditEntry, [BrewMCPOverlapFinding]) {
        guard let rawText = String(data: data, encoding: .utf8) else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration file is not valid UTF-8."
            )
            return (entry, [])
        }
        if Self.containsJSONCComments(rawText) {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration contains JSONC comments and requires manual verification."
            )
            return (entry, [])
        }

        guard
            let root = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
        else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration file is not a valid JSON object."
            )
            return (entry, [])
        }

        let servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        var overlaps: [BrewMCPOverlapFinding] = []
        for (serverName, rawDef) in servers {
            guard let def = rawDef as? [String: Any] else { continue }
            let cmd = (def["command"] as? String) ?? ""
            let args = (def["args"] as? [String]) ?? []
            if Self.isBrewMCPServerEntry(command: cmd, args: args) {
                overlaps.append(
                    BrewMCPOverlapFinding(client: client, configPath: configPath, serverName: serverName)
                )
            }
        }
        overlaps.sort { $0.serverName < $1.serverName }

        guard
            let cmdrackDef = servers[Self.mcpServerKey] as? [String: Any],
            let commandPath = cmdrackDef["command"] as? String,
            !commandPath.isEmpty
        else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .notConfigured,
                detail: "CmdRack MCP server is not registered in this client."
            )
            return (entry, overlaps)
        }

        let entry = evaluateRegisteredCommandPath(
            commandPath,
            client: client,
            configPath: configPath,
            expectedCLIPath: expectedCLIPath
        )
        return (entry, overlaps)
    }

    private func auditTOMLConfig(
        text: String,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> (RegisteredClientAuditEntry, [BrewMCPOverlapFinding]) {
        var currentSection: String?
        var cmdrackCommand: String?
        var currentSectionCommand: String?
        var currentSectionHasMCPServerArg = false
        var overlaps: [BrewMCPOverlapFinding] = []

        func finalizeSection() {
            guard let section = currentSection, let cmd = currentSectionCommand else { return }
            if section == "mcp_servers.\(Self.mcpServerKey)" {
                cmdrackCommand = cmd
            }
            if section.hasPrefix("mcp_servers."),
                currentSectionHasMCPServerArg,
                Self.isBrewExecutableCommand(cmd)
            {
                let name = String(section.dropFirst("mcp_servers.".count))
                overlaps.append(BrewMCPOverlapFinding(client: client, configPath: configPath, serverName: name))
            }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                finalizeSection()
                currentSection = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                currentSectionCommand = nil
                currentSectionHasMCPServerArg = false
                continue
            }
            if let match = trimmed.firstMatch(of: #/^command\s*=\s*(.+)$/#) {
                currentSectionCommand = Self.parseTOMLStringValue(String(match.output.1))
            } else if trimmed.hasPrefix("args"),
                trimmed.contains("\"mcp-server\"") || trimmed.contains("'mcp-server'")
            {
                currentSectionHasMCPServerArg = true
            }
        }
        finalizeSection()
        overlaps.sort { $0.serverName < $1.serverName }

        guard let cmdrackCommand else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .notConfigured,
                detail: "CmdRack MCP server is not registered in this TOML config."
            )
            return (entry, overlaps)
        }

        let entry = evaluateRegisteredCommandPath(
            cmdrackCommand,
            client: client,
            configPath: configPath,
            expectedCLIPath: expectedCLIPath
        )
        return (entry, overlaps)
    }

    internal static func parseTOMLStringValue(_ rawRHS: String) -> String? {
        let trimmed = rawRHS.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return nil }

        // TOML literal string ('...') — no escape sequences.
        if first == "'" {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            guard let closeIndex = trimmed[afterOpen...].firstIndex(of: "'") else {
                return nil
            }
            return String(trimmed[afterOpen..<closeIndex])
        }

        // TOML basic string ("...") — decode standard escape sequences.
        guard first == "\"" else { return nil }
        var result = ""
        var index = trimmed.index(after: trimmed.startIndex)
        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if ch == "\"" {
                return result
            }
            if ch == "\\" {
                let next = trimmed.index(after: index)
                guard next < trimmed.endIndex else { return nil }
                let esc = trimmed[next]
                switch esc {
                case "\"":
                    result.append("\"")
                    index = trimmed.index(after: next)
                case "\\":
                    result.append("\\")
                    index = trimmed.index(after: next)
                case "n":
                    result.append("\n")
                    index = trimmed.index(after: next)
                case "r":
                    result.append("\r")
                    index = trimmed.index(after: next)
                case "t":
                    result.append("\t")
                    index = trimmed.index(after: next)
                case "b":
                    result.append("\u{08}")
                    index = trimmed.index(after: next)
                case "f":
                    result.append("\u{0C}")
                    index = trimmed.index(after: next)
                case "u", "U":
                    let hexLen = (esc == "u") ? 4 : 8
                    let hexStart = trimmed.index(after: next)
                    guard let hexEnd = trimmed.index(hexStart, offsetBy: hexLen, limitedBy: trimmed.endIndex),
                        let codePoint = UInt32(trimmed[hexStart..<hexEnd], radix: 16),
                        let scalar = UnicodeScalar(codePoint)
                    else {
                        return nil
                    }
                    result.unicodeScalars.append(scalar)
                    index = hexEnd
                default:
                    return nil
                }
            } else {
                result.append(ch)
                index = trimmed.index(after: index)
            }
        }
        return nil
    }

    private func evaluateRegisteredCommandPath(
        _ commandPath: String,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> RegisteredClientAuditEntry {
        let commandURL = URL(fileURLWithPath: commandPath)
        let resolvedCommandURL = commandURL.resolvingSymlinksInPath().standardizedFileURL
        let isRegular = (try? resolvedCommandURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        guard isRegular && FileManager.default.isExecutableFile(atPath: resolvedCommandURL.path) else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .missingBinary,
                detail: "Registered cmdrack executable does not exist or is not executable."
            )
        }

        // Require embedded `cmdrack` helper path (`Contents/Helpers/cmdrack` or legacy `Contents/MacOS/cmdrack`).
        guard
            Self.isCmdRackManagedSymlinkTarget(resolvedCommandURL.path),
            let bundleURL = AppPaths.resolveHostAppBundleURL(from: resolvedCommandURL)
        else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .unsupportedInstallLocation,
                detail: "Registered command path does not resolve to an embedded CmdRack.app cmdrack helper."
            )
        }

        guard paths.isSupportedAppInstallLocation(bundleURL) else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .unsupportedInstallLocation,
                detail: "Registered CmdRack.app is outside /Applications or ~/Applications."
            )
        }

        let resolvedCommandPath = resolvedCommandURL.path
        if let expectedCLIPath, resolvedCommandPath != expectedCLIPath {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .staleBundlePath,
                detail: "Registered cmdrack path points to a different CmdRack.app location."
            )
        }

        return RegisteredClientAuditEntry(
            client: client,
            configPath: configPath,
            registeredCommandPath: commandPath,
            health: .healthy,
            detail: "Registered cmdrack MCP server path is valid and executable."
        )
    }

    private static func isBrewMCPServerEntry(command: String, args: [String]) -> Bool {
        isBrewExecutableCommand(command) && args.contains("mcp-server")
    }

    private static func isBrewExecutableCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "brew" || trimmed.hasSuffix("/brew")
    }

    // MARK: - Symlink Helpers

    private enum SymlinkPlacementOutcome {
        case installed
        case unrelatedConflict
        case notWritable
        case failed(String)
    }

    private static func resolveSymlinkTargetURL(_ targetPath: String, relativeTo symlinkURL: URL) -> URL {
        if targetPath.hasPrefix("/") {
            return URL(fileURLWithPath: targetPath).resolvingSymlinksInPath().standardizedFileURL
        }
        return URL(
            fileURLWithPath: targetPath,
            relativeTo: symlinkURL.deletingLastPathComponent()
        ).resolvingSymlinksInPath().standardizedFileURL
    }

    private static func verifiedManagedSymlinkIdentity(at url: URL) -> UnsafeDarwinBridge.SymlinkIdentity? {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists, status.isSymlink, let inode = status.inode else {
            return nil
        }
        guard let rawTarget = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path) else {
            return nil
        }
        let resolvedTarget = resolveSymlinkTargetURL(rawTarget, relativeTo: url)
        guard isCmdRackManagedSymlinkTarget(resolvedTarget.path) else {
            return nil
        }
        return UnsafeDarwinBridge.SymlinkIdentity(
            inode: inode,
            deviceID: status.deviceID,
            destination: rawTarget
        )
    }

    private static func inspectSymlinkLocation(
        at url: URL,
        expectedCLIPath: String?
    ) -> CLISymlinkLocationState {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists else {
            return .notPresent
        }
        guard status.isSymlink else {
            return .unrelatedFile
        }
        guard let targetPath = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path) else {
            return .unrelatedSymlink(targetPath: "<unreadable>")
        }
        let resolvedURL = resolveSymlinkTargetURL(targetPath, relativeTo: url)
        guard isCmdRackManagedSymlinkTarget(resolvedURL.path) else {
            return .unrelatedSymlink(targetPath: targetPath)
        }

        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        let executable = isRegular && FileManager.default.isExecutableFile(atPath: resolvedURL.path)
        let matchesExpected = expectedCLIPath.map { resolvedURL.path == $0 }
        return .managedSymlink(
            targetPath: targetPath,
            isTargetExecutable: executable,
            matchesExpectedBundle: matchesExpected
        )
    }

    private func tryPlaceManagedSymlink(
        at symlinkURL: URL,
        pointingTo targetURL: URL
    ) -> SymlinkPlacementOutcome {
        let fileManager = FileManager.default
        return Self.pathLocks.withLock(for: symlinkURL) { () -> SymlinkPlacementOutcome in
            let state = Self.inspectSymlinkLocation(at: symlinkURL, expectedCLIPath: nil)
            let replacingIdentity: UnsafeDarwinBridge.SymlinkIdentity?
            switch state {
            case .unrelatedFile, .unrelatedSymlink:
                return .unrelatedConflict
            case .managedSymlink:
                guard let identity = Self.verifiedManagedSymlinkIdentity(at: symlinkURL) else {
                    return .unrelatedConflict
                }
                replacingIdentity = identity
            case .notPresent:
                replacingIdentity = nil
            }

            let parentDir = symlinkURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                do {
                    try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                } catch {
                    if Self.isPermissionDeniedError(error) {
                        return .notWritable
                    }
                    return .failed(error.localizedDescription)
                }
            }

            switch UnsafeDarwinBridge.placeSymlinkAtomically(
                atPath: symlinkURL.path,
                destinationPath: targetURL.path,
                replacing: replacingIdentity
            ) {
            case .installed:
                return .installed
            case .permissionDenied:
                return .notWritable
            case .conflictExists:
                return .unrelatedConflict
            case let .failed(detail):
                return .failed(detail)
            }
        }
    }

    internal static func isPermissionDeniedError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == CocoaError.Code.fileWriteNoPermission.rawValue
                || nsError.code == CocoaError.Code.fileWriteVolumeReadOnly.rawValue
            {
                return true
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(POSIXErrorCode.EACCES.rawValue)
                || nsError.code == Int(POSIXErrorCode.EPERM.rawValue)
                || nsError.code == Int(POSIXErrorCode.EROFS.rawValue)
            {
                return true
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDeniedError(underlying)
        }
        return false
    }
}

/// Process-wide per-canonical-path synchronous lock table protecting config files and CLI symlinks
/// against concurrent in-process read-modify-write races.
private final class ConfigPathLockTable: Sendable {
    private final class EntryLock: Sendable {
        let mutex = Mutex<Void>(())
    }

    private let locks = Mutex<[String: EntryLock]>([:])

    func withLock<T>(for url: URL, body: () -> T) -> T {
        let entry = lockEntry(for: url)
        return entry.mutex.withLock { _ in
            body()
        }
    }

    func withLock<T>(for url: URL, body: () throws(RackError) -> T) throws(RackError) -> T {
        let entry = lockEntry(for: url)
        return try entry.mutex.withLock { _ throws(RackError) in
            try body()
        }
    }

    private func lockEntry(for url: URL) -> EntryLock {
        let key = canonicalKey(for: url)
        return locks.withLock { table -> EntryLock in
            if let existing = table[key] {
                return existing
            }
            let created = EntryLock()
            table[key] = created
            return created
        }
    }

    private func canonicalKey(for url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}

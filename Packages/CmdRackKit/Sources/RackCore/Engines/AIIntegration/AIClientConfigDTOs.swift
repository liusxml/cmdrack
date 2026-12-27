public import Foundation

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

public enum CLISymlinkDriftKind: String, Codable, Sendable, Equatable {
    case brokenTarget = "broken_target"
    case nonExecutableTarget = "non_executable_target"
    case appTranslocation = "app_translocation"
    case staleBundlePath = "stale_bundle_path"
    case unrelatedConflict = "unrelated_conflict"
}

public struct CLISymlinkDriftFinding: Codable, Sendable, Equatable {
    public let path: String
    public let targetPath: String?
    public let kind: CLISymlinkDriftKind
    public let detail: String

    public init(path: String, targetPath: String?, kind: CLISymlinkDriftKind, detail: String) {
        self.path = path
        self.targetPath = targetPath
        self.kind = kind
        self.detail = detail
    }
}

public struct AIClientAuditReport: Codable, Sendable, Equatable {
    public let entries: [RegisteredClientAuditEntry]
    public let brewMCPOverlaps: [BrewMCPOverlapFinding]
    public let cliSymlinkDrifts: [CLISymlinkDriftFinding]

    public var hasBrewMCPOverlapRisk: Bool {
        !brewMCPOverlaps.isEmpty
    }

    public var hasCLISymlinkDrift: Bool {
        !cliSymlinkDrifts.isEmpty
    }

    public init(
        entries: [RegisteredClientAuditEntry],
        brewMCPOverlaps: [BrewMCPOverlapFinding],
        cliSymlinkDrifts: [CLISymlinkDriftFinding] = []
    ) {
        self.entries = entries
        self.brewMCPOverlaps = brewMCPOverlaps
        self.cliSymlinkDrifts = cliSymlinkDrifts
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

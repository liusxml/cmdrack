public import Foundation
import os

public struct BrewEnvPatchResult: Sendable, Equatable {
    public let fileURL: URL
    public let backupURL: URL?
    public let previousContent: String?
    public let updatedContent: String
    public let didModifyFile: Bool

    public init(
        fileURL: URL,
        backupURL: URL? = nil,
        previousContent: String? = nil,
        updatedContent: String,
        didModifyFile: Bool
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL
        self.previousContent = previousContent
        self.updatedContent = updatedContent
        self.didModifyFile = didModifyFile
    }
}

/// Line-level surgical patcher and reader for Homebrew 7.x `brew.env` files.
///
/// Enforces Homebrew `bin/brew` invariants:
/// - Lowercase proxy keys (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`)
/// - Unquoted values (Homebrew's `export "${line?}"` does not strip quotes)
/// - Mandatory trailing `\n` (`while read -r line` drops unterminated final lines)
/// - Disabled keys are deleted (never written as `KEY=""` because Homebrew `:set` treats empty values as set)
/// - Credentials are URL-encoded cleanly, existing files are backed up under `backups/<timestamp>/`,
///   and writes land atomically with `0o600` permissions via `UnsafeDarwinBridge.createSecureFileAtomically`.

// MARK: - ProxySyncService Models

/// Read-only warning reported when a system-level `brew.env` file sets proxy keys or forces system priority.
public struct SystemBrewEnvOverrideWarning: Codable, Sendable, Equatable, Hashable {
    public let filePath: String
    public let overridingKeys: [String]
    public let systemEnvTakesPriority: Bool

    public init(filePath: String, overridingKeys: [String], systemEnvTakesPriority: Bool) {
        self.filePath = filePath
        self.overridingKeys = overridingKeys
        self.systemEnvTakesPriority = systemEnvTakesPriority
    }
}

/// Live proxy configuration snapshot read directly from native `brew.env`, `vfox config --list`, and macOS system proxy.
public struct ProxySyncSnapshot: Sendable, Equatable {
    public let mode: ProxyMode
    public let effectiveConfig: ProxyConfig
    public let brewEnvConfig: ProxyConfig
    public let vfoxProxyEnabled: Bool
    public let vfoxProxyURL: String?
    public let vfoxConfigAvailable: Bool
    public let systemProxy: UnsafeDarwinBridge.SystemProxySettings?
    public let systemOverrideWarnings: [SystemBrewEnvOverrideWarning]
    public let systemEnvTakesPriority: Bool

    public init(
        mode: ProxyMode,
        effectiveConfig: ProxyConfig,
        brewEnvConfig: ProxyConfig,
        vfoxProxyEnabled: Bool,
        vfoxProxyURL: String?,
        vfoxConfigAvailable: Bool,
        systemProxy: UnsafeDarwinBridge.SystemProxySettings?,
        systemOverrideWarnings: [SystemBrewEnvOverrideWarning],
        systemEnvTakesPriority: Bool
    ) {
        self.mode = mode
        self.effectiveConfig = effectiveConfig
        self.brewEnvConfig = brewEnvConfig
        self.vfoxProxyEnabled = vfoxProxyEnabled
        self.vfoxProxyURL = vfoxProxyURL
        self.vfoxConfigAvailable = vfoxConfigAvailable
        self.systemProxy = systemProxy
        self.systemOverrideWarnings = systemOverrideWarnings
        self.systemEnvTakesPriority = systemEnvTakesPriority
    }
}

/// Subprocess environment mutation explicitly clearing inherited proxy variables before applying active ones.
public struct RuntimeEnvironmentMutation: Sendable, Equatable {
    public let removals: Set<String>
    public let additions: [String: String]

    public init(removals: Set<String>, additions: [String: String]) {
        self.removals = removals
        self.additions = additions
    }
}

/// Outcome returned after applying a proxy configuration mode via `ProxySyncService.apply(_:)`.
public struct ProxyApplyResult: Sendable, Equatable {
    public let mode: ProxyMode
    public let appliedConfig: ProxyConfig
    public let runtimeEnvironment: [String: String]
    public let runtimeEnvironmentRemovals: Set<String>
    public let brewEnvBackupURL: URL?
    public let vfoxConfigPermissionsTightened: Bool
    public let systemOverrideWarnings: [SystemBrewEnvOverrideWarning]

    public init(
        mode: ProxyMode,
        appliedConfig: ProxyConfig,
        runtimeEnvironment: [String: String],
        runtimeEnvironmentRemovals: Set<String> = ProxySyncService.managedProxyEnvironmentKeys,
        brewEnvBackupURL: URL? = nil,
        vfoxConfigPermissionsTightened: Bool = false,
        systemOverrideWarnings: [SystemBrewEnvOverrideWarning] = []
    ) {
        self.mode = mode
        self.appliedConfig = appliedConfig
        self.runtimeEnvironment = runtimeEnvironment
        self.runtimeEnvironmentRemovals = runtimeEnvironmentRemovals
        self.brewEnvBackupURL = brewEnvBackupURL
        self.vfoxConfigPermissionsTightened = vfoxConfigPermissionsTightened
        self.systemOverrideWarnings = systemOverrideWarnings
    }
}

// MARK: - Internal Synchronization Primitives

internal final class ObservedVfoxProxyCache: Sendable {
    struct State: Sendable {
        var enabled = false
        var url: String?
    }

    internal let state = OSAllocatedUnfairLock(initialState: State())

    func read() -> State {
        state.withLock { $0 }
    }

    func update(enabled: Bool, url: String?) {
        state.withLock {
            $0.enabled = enabled
            $0.url = url
        }
    }
}

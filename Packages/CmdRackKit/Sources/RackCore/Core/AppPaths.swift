public import Foundation

/// Single source of truth for all CmdRack-managed and native engine paths.
/// Supports `isolated(root:environment:)` for fully offline, hermetic tests.
public struct AppPaths: Sendable, Equatable {
    public static let defaultHomebrewPrefix = "/opt/homebrew"
    public static let defaultApplicationsPath = "/Applications"
    public static let defaultSystemEtcBrewEnvPath = "/etc/homebrew/brew.env"

    public let homeDirectoryURL: URL
    public let homebrewPrefixURL: URL
    public let defaultApplicationsDirectoryURL: URL
    public let systemEtcBrewEnvURL: URL
    public let environment: [String: String]

    public init(
        homeDirectoryURL: URL,
        homebrewPrefixURL: URL? = nil,
        defaultApplicationsDirectoryURL: URL = URL(
            fileURLWithPath: AppPaths.defaultApplicationsPath,
            isDirectory: true
        ),
        systemEtcBrewEnvURL: URL = URL(
            fileURLWithPath: AppPaths.defaultSystemEtcBrewEnvPath,
            isDirectory: false
        ),
        environment: [String: String] = [:]
    ) {
        let normalizedHome = homeDirectoryURL.standardizedFileURL
        self.homeDirectoryURL = normalizedHome
        self.environment = environment
        self.defaultApplicationsDirectoryURL = defaultApplicationsDirectoryURL.standardizedFileURL
        self.systemEtcBrewEnvURL = systemEtcBrewEnvURL.standardizedFileURL

        if let homebrewPrefixURL {
            self.homebrewPrefixURL = homebrewPrefixURL.standardizedFileURL
        } else if let envPrefix = Self.nonEmptyEnv("HOMEBREW_PREFIX", in: environment) {
            self.homebrewPrefixURL = Self.expandTilde(envPrefix, homeDirectoryURL: normalizedHome)
        } else {
            self.homebrewPrefixURL = URL(fileURLWithPath: Self.defaultHomebrewPrefix, isDirectory: true)
        }
    }

    /// Creates paths bound to the live user home directory and current process environment.
    public static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppPaths {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        return AppPaths(homeDirectoryURL: homeURL, environment: environment)
    }

    /// Creates a hermetically isolated path layout rooted inside `root` for unit tests.
    public static func isolated(
        root: URL,
        environment: [String: String] = [:]
    ) -> AppPaths {
        let normalizedRoot = root.standardizedFileURL
        let prefixURL: URL
        if let envPrefix = nonEmptyEnv("HOMEBREW_PREFIX", in: environment) {
            prefixURL = expandTilde(envPrefix, homeDirectoryURL: normalizedRoot)
        } else {
            prefixURL = normalizedRoot.appendingPathComponent("opt/homebrew", isDirectory: true)
        }
        return AppPaths(
            homeDirectoryURL: normalizedRoot,
            homebrewPrefixURL: prefixURL,
            defaultApplicationsDirectoryURL: normalizedRoot.appendingPathComponent(
                "Applications",
                isDirectory: true
            ),
            systemEtcBrewEnvURL:
                normalizedRoot
                .appendingPathComponent("etc", isDirectory: true)
                .appendingPathComponent("homebrew", isDirectory: true)
                .appendingPathComponent("brew.env", isDirectory: false),
            environment: environment
        )
    }

    // MARK: - CmdRack Managed Directories & Files

    public var appSupportDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("CmdRack", isDirectory: true)
    }

    public var stateDBURL: URL {
        appSupportDirURL.appendingPathComponent("state.db", isDirectory: false)
    }

    public var plansDirURL: URL {
        appSupportDirURL.appendingPathComponent("plans", isDirectory: true)
    }

    public var backupsDirURL: URL {
        appSupportDirURL.appendingPathComponent("backups", isDirectory: true)
    }

    public var cachesDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("CmdRack", isDirectory: true)
    }

    public var catalogDBURL: URL {
        cachesDirURL.appendingPathComponent("catalog.db", isDirectory: false)
    }

    public var downloadsDirURL: URL {
        cachesDirURL.appendingPathComponent("downloads", isDirectory: true)
    }

    public var ptySessionsDirURL: URL {
        appSupportDirURL.appendingPathComponent("pty-sessions", isDirectory: true)
    }

    public var logsDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("CmdRack", isDirectory: true)
    }

    public var mcpLogFileURL: URL {
        logsDirURL.appendingPathComponent("mcp.jsonl", isDirectory: false)
    }

    /// Fixed managed shell directory (`$HOME/.config/cmdrack/`), intentionally unaffected by `XDG_CONFIG_HOME`.
    public var managedShellDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: true)
    }

    /// Fixed managed shell snippet (`$HOME/.config/cmdrack/shell.zsh`).
    public var managedShellFileURL: URL {
        managedShellDirURL.appendingPathComponent("shell.zsh", isDirectory: false)
    }

    // MARK: - Native Homebrew Paths

    public var homebrewExecutableURL: URL {
        homebrewPrefixURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("brew", isDirectory: false)
    }

    public var homebrewCellarURL: URL {
        homebrewPrefixURL.appendingPathComponent("Cellar", isDirectory: true)
    }

    public var homebrewCaskroomURL: URL {
        homebrewPrefixURL.appendingPathComponent("Caskroom", isDirectory: true)
    }

    public var varHomebrewDirURL: URL {
        homebrewPrefixURL.appendingPathComponent("var/homebrew", isDirectory: true)
    }

    public var homebrewLocksDirURL: URL {
        varHomebrewDirURL.appendingPathComponent("locks", isDirectory: true)
    }

    public var varHomebrewPinnedDirURL: URL {
        varHomebrewDirURL.appendingPathComponent("pinned", isDirectory: true)
    }

    public var varHomebrewPinnedCasksDirURL: URL {
        varHomebrewDirURL.appendingPathComponent("pinned_casks", isDirectory: true)
    }

    /// Resolves the authoritative user-level Homebrew config directory following Homebrew 7.x `bin/brew`:
    /// `$XDG_CONFIG_HOME/homebrew` -> `$HOMEBREW_XDG_CONFIG_HOME/homebrew` -> `~/.homebrew`.
    public var authoritativeBrewUserConfigDirURL: URL {
        if let xdg = Self.nonEmptyEnv("XDG_CONFIG_HOME", in: environment) {
            return Self.expandTilde(xdg, homeDirectoryURL: homeDirectoryURL)
                .appendingPathComponent("homebrew", isDirectory: true)
        }
        if let hbXdg = Self.nonEmptyEnv("HOMEBREW_XDG_CONFIG_HOME", in: environment) {
            return Self.expandTilde(hbXdg, homeDirectoryURL: homeDirectoryURL)
                .appendingPathComponent("homebrew", isDirectory: true)
        }
        return homeDirectoryURL.appendingPathComponent(".homebrew", isDirectory: true)
    }

    /// Resolves the authoritative user-level `brew.env` inside `authoritativeBrewUserConfigDirURL`.
    public var authoritativeBrewEnvURL: URL {
        authoritativeBrewUserConfigDirURL.appendingPathComponent("brew.env", isDirectory: false)
    }

    public var brewTrustJSONURL: URL {
        authoritativeBrewUserConfigDirURL.appendingPathComponent("trust.json", isDirectory: false)
    }

    public var brewServicesEnvDirURL: URL {
        authoritativeBrewUserConfigDirURL.appendingPathComponent("services", isDirectory: true)
    }

    public var brewInternalAPIDirURL: URL {
        homeDirectoryURL.appendingPathComponent("Library/Caches/Homebrew/api/internal", isDirectory: true)
    }

    /// System-level `brew.env` locations checked read-only for override diagnostics.
    public var systemBrewEnvURLs: [URL] {
        [
            systemEtcBrewEnvURL,
            homebrewPrefixURL
                .appendingPathComponent("etc", isDirectory: true)
                .appendingPathComponent("homebrew", isDirectory: true)
                .appendingPathComponent("brew.env", isDirectory: false),
        ]
    }

    /// Resolves the target `.app` directory for Homebrew Casks by parsing `--appdir` from
    /// `HOMEBREW_CASK_OPTS`, falling back to `defaultApplicationsDirectoryURL` (`/Applications`).
    public var homebrewCaskAppDirURL: URL {
        guard let opts = Self.nonEmptyEnv("HOMEBREW_CASK_OPTS", in: environment),
            let parsedAppDir = Self.extractCaskAppDir(from: opts)
        else {
            return defaultApplicationsDirectoryURL
        }
        return Self.expandTilde(parsedAppDir, homeDirectoryURL: homeDirectoryURL)
    }

    // MARK: - Native vfox Paths (Phase 0 Spike 2 Locked)

    /// Fixed `$HOME/.vfox/` root where `config.yaml`, `sdks/`, and `tmp/` always reside regardless of `VFOX_HOME`.
    public var vfoxConfigRootDirURL: URL {
        homeDirectoryURL.appendingPathComponent(".vfox", isDirectory: true)
    }

    /// Fixed `$HOME/.vfox/config.yaml`.
    public var vfoxConfigFileURL: URL {
        vfoxConfigRootDirURL.appendingPathComponent("config.yaml", isDirectory: false)
    }

    /// Primary `vfox` plugin directory: `$VFOX_HOME/plugin` when `VFOX_HOME` is set, otherwise `$HOME/.vfox/plugin`.
    public var vfoxPluginsDirURL: URL {
        if let vfoxHome = Self.nonEmptyEnv("VFOX_HOME", in: environment) {
            return Self.expandTilde(vfoxHome, homeDirectoryURL: homeDirectoryURL)
                .appendingPathComponent("plugin", isDirectory: true)
        }
        return vfoxConfigRootDirURL.appendingPathComponent("plugin", isDirectory: true)
    }

    /// Legacy fallback `vfox` plugin directory (`~/.version-fox/plugin`).
    public var vfoxLegacyPluginsDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent(".version-fox", isDirectory: true)
            .appendingPathComponent("plugin", isDirectory: true)
    }

    /// Resolves `storage.sdkPath` if configured, otherwise `$HOME/.vfox/sdks`.
    public func vfoxSDKsDirURL(configuredSDKPath: String? = nil) -> URL {
        if let configuredSDKPath {
            let trimmed = configuredSDKPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return Self.expandTilde(trimmed, homeDirectoryURL: homeDirectoryURL)
            }
        }
        return vfoxConfigRootDirURL.appendingPathComponent("sdks", isDirectory: true)
    }

    public var vfoxExecutableURL: URL {
        homebrewPrefixURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("vfox", isDirectory: false)
    }

    // MARK: - Native Zsh Startup Chain Paths

    /// Resolves `$ZDOTDIR` when set, falling back to `$HOME`.
    public var zdotdirURL: URL {
        if let zdotdir = Self.nonEmptyEnv("ZDOTDIR", in: environment) {
            return Self.expandTilde(zdotdir, homeDirectoryURL: homeDirectoryURL)
        }
        return homeDirectoryURL
    }

    public var targetZshenvURL: URL {
        zdotdirURL.appendingPathComponent(".zshenv", isDirectory: false)
    }

    public var targetZprofileURL: URL {
        zdotdirURL.appendingPathComponent(".zprofile", isDirectory: false)
    }

    public var targetZshrcURL: URL {
        zdotdirURL.appendingPathComponent(".zshrc", isDirectory: false)
    }

    // MARK: - External AI Client Paths

    public var claudeDesktopConfigURL: URL {
        homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Claude", isDirectory: true)
            .appendingPathComponent("claude_desktop_config.json", isDirectory: false)
    }

    // MARK: - Host App Bundle Resolution

    /// Resolves the enclosing `.app` bundle root from an executable path such as
    /// `/Applications/CmdRack.app/Contents/Helpers/cmdrack` or `.../Contents/MacOS/CmdRack`.
    public static func resolveHostAppBundleURL(from executableURL: URL) -> URL? {
        let resolved = executableURL.resolvingSymlinksInPath().standardizedFileURL
        let codeDir = resolved.deletingLastPathComponent()
        guard codeDir.lastPathComponent == "MacOS" || codeDir.lastPathComponent == "Helpers" else {
            return nil
        }
        let contentsDir = codeDir.deletingLastPathComponent()
        guard contentsDir.lastPathComponent == "Contents" else {
            return nil
        }
        let bundleDir = contentsDir.deletingLastPathComponent()
        guard bundleDir.pathExtension == "app" else {
            return nil
        }
        return bundleDir
    }

    /// Returns `<AppBundle>/Contents/Helpers/cmdrack`, placing the embedded CLI in `Contents/Helpers`
    /// per Apple's *Placing content in a bundle* guidance to prevent APFS case-insensitive collisions
    /// with `Contents/MacOS/CmdRack`.
    public static func embeddedCLIExecutableURL(inAppBundle appBundleURL: URL) -> URL {
        appBundleURL
            .standardizedFileURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: false)
    }

    /// Returns `true` only when `appBundleURL` resides directly under `/Applications/` or `~/Applications/`,
    /// rejecting read-only `.dmg` `/Volumes/` mounts and macOS App Translocation temporary paths.
    public func isSupportedAppInstallLocation(_ appBundleURL: URL) -> Bool {
        let resolved = appBundleURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathExtension == "app" else {
            return false
        }
        let parentPath = resolved.deletingLastPathComponent().path
        let systemAppsPath = URL(fileURLWithPath: Self.defaultApplicationsPath)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let userAppsPath = homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        return parentPath == systemAppsPath || parentPath == userAppsPath
    }

    // MARK: - Helpers

    public static func expandTilde(_ rawPath: String, homeDirectoryURL: URL) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return homeDirectoryURL.standardizedFileURL
        }
        if trimmed.hasPrefix("~/") {
            let relative = String(trimmed.dropFirst(2))
            return homeDirectoryURL.appendingPathComponent(relative).standardizedFileURL
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL
    }

    private static func nonEmptyEnv(_ key: String, in environment: [String: String]) -> String? {
        guard let raw = environment[key] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Matches Homebrew 7.x `cask/config.rb` (`Homebrew::EnvConfig.cask_opts`):
    /// only `--appdir=<value>` tokens containing `=` are recognized, and the last assignment wins.
    private static func extractCaskAppDir(from options: String) -> String? {
        let tokens = tokenizeShellWords(options)
        var resolved: String?
        for token in tokens where token.hasPrefix("--appdir=") {
            let value = String(token.dropFirst("--appdir=".count))
            if !value.isEmpty {
                resolved = value
            }
        }
        return resolved
    }

    /// Tokenizes `HOMEBREW_CASK_OPTS` with Ruby `Shellwords.shellsplit`-compatible quoting and backslash escapes.
    private static func tokenizeShellWords(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var hasToken = false
        var quote: Character?
        var escaping = false

        for char in input {
            if escaping {
                if quote == "\"" {
                    if char == "\"" || char == "\\" || char == "$" || char == "`" {
                        current.append(char)
                    } else if char != "\n" {
                        current.append("\\")
                        current.append(char)
                    }
                } else if char != "\n" {
                    current.append(char)
                }
                escaping = false
                hasToken = true
                continue
            }

            if let activeQuote = quote {
                if char == activeQuote {
                    quote = nil
                } else if activeQuote == "\"", char == "\\" {
                    escaping = true
                } else {
                    current.append(char)
                }
                hasToken = true
                continue
            }

            if char == "\\" {
                escaping = true
                hasToken = true
            } else if char == "\"" || char == "'" {
                quote = char
                hasToken = true
            } else if char.isWhitespace {
                if hasToken {
                    result.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(char)
                hasToken = true
            }
        }

        if escaping {
            current.append("\\")
        }
        if hasToken {
            result.append(current)
        }
        return result
    }
}

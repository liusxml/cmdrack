public import Foundation

public enum RackError: Error, LocalizedError, Sendable, Equatable {
    case brewNotInstalled
    case vfoxNotInstalled
    case cltNotInstalled
    case engineBusy(engine: String, activeTask: String)
    case sudoRequired(package: String)
    case proxyProtocolUnsupported(scheme: String, target: String)
    case shellSyntaxInvalid(stderr: String)
    case configSymlinkDetected(path: String, target: String)
    case invalidEnvVarName(name: String)
    case forbiddenEnvVarOverwrite(name: String)
    case pkgSignatureInvalid(detail: String)
    case brewPrefixNotWritable(path: String)
    case vfoxPluginNotInstalled(plugin: String)
    case planNotFoundOrExpired(planID: String)
    case invalidPlanID(raw: String)
    case rateLimited(source: String, retryAfter: Int?)
    case jsonDecodeFailed(source: String, detail: String)
    case invalidAppInstallLocation(currentPath: String)
    case ioError(path: String, detail: String)
    case databaseError(detail: String)
    case networkError(detail: String)
    case commandFailed(command: String, exitCode: Int32, stderrSummary: String)

    /// Stable machine-readable error code for CLI and MCP JSON envelopes.
    public var code: String {
        switch self {
        case .brewNotInstalled:
            "brew_not_installed"
        case .vfoxNotInstalled:
            "vfox_not_installed"
        case .cltNotInstalled:
            "clt_not_installed"
        case .engineBusy:
            "engine_busy"
        case .sudoRequired:
            "sudo_required"
        case .proxyProtocolUnsupported:
            "proxy_protocol_unsupported"
        case .shellSyntaxInvalid:
            "shell_syntax_invalid"
        case .configSymlinkDetected:
            "config_symlink_detected"
        case .invalidEnvVarName:
            "invalid_env_var_name"
        case .forbiddenEnvVarOverwrite:
            "forbidden_env_var_overwrite"
        case .pkgSignatureInvalid:
            "pkg_signature_invalid"
        case .brewPrefixNotWritable:
            "brew_prefix_not_writable"
        case .vfoxPluginNotInstalled:
            "vfox_plugin_not_installed"
        case .planNotFoundOrExpired:
            "plan_not_found_or_expired"
        case .invalidPlanID:
            "invalid_plan_id"
        case .rateLimited:
            "rate_limited"
        case .jsonDecodeFailed:
            "json_decode_failed"
        case .invalidAppInstallLocation:
            "invalid_app_install_location"
        case .ioError:
            "io_error"
        case .databaseError:
            "database_error"
        case .networkError:
            "network_error"
        case .commandFailed:
            "command_failed"
        }
    }

    /// Exit code mapping per CLI specification (`2` validation, `3` missing dependency/prerequisite, `1` general).
    public var cliExitCode: CLIExitCode {
        switch self {
        case .brewNotInstalled, .vfoxNotInstalled, .cltNotInstalled,
            .brewPrefixNotWritable, .vfoxPluginNotInstalled, .invalidAppInstallLocation:
            .dependencyMissing
        case .proxyProtocolUnsupported, .shellSyntaxInvalid,
            .invalidEnvVarName, .forbiddenEnvVarOverwrite, .invalidPlanID:
            .validationError
        case .engineBusy, .sudoRequired, .configSymlinkDetected, .pkgSignatureInvalid,
            .planNotFoundOrExpired, .rateLimited, .jsonDecodeFailed,
            .ioError, .databaseError, .networkError, .commandFailed:
            .generalError
        }
    }

    public var errorDescription: String? {
        localizedDescription(locale: .current)
    }

    public var recoverySuggestion: String? {
        localizedRecoverySuggestion(locale: .current)
    }

    public func localizedDescription(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            Self.localized(
                "error.brew_not_installed.description",
                defaultValue: "Homebrew is not installed at /opt/homebrew/bin/brew.",
                locale: locale
            )
        case .vfoxNotInstalled:
            Self.localized(
                "error.vfox_not_installed.description",
                defaultValue: "vfox is not installed.",
                locale: locale
            )
        case .cltNotInstalled:
            Self.localized(
                "error.clt_not_installed.description",
                defaultValue: "Xcode Command Line Tools are not installed.",
                locale: locale
            )
        case let .engineBusy(engine, activeTask):
            Self.localized(
                "error.engine_busy.description",
                defaultValue: "Engine \(engine) is busy running \(activeTask).",
                locale: locale
            )
        case let .sudoRequired(package):
            Self.localized(
                "error.sudo_required.description",
                defaultValue: "Administrator privileges are required to operate on \(package).",
                locale: locale
            )
        case let .proxyProtocolUnsupported(scheme, target):
            Self.localized(
                "error.proxy_protocol_unsupported.description",
                defaultValue: "Proxy protocol '\(scheme)' is not supported by \(target).",
                locale: locale
            )
        case let .shellSyntaxInvalid(stderr):
            Self.localized(
                "error.shell_syntax_invalid.description",
                defaultValue: "Zsh syntax validation failed: \(stderr)",
                locale: locale
            )
        case let .configSymlinkDetected(path, target):
            Self.localized(
                "error.config_symlink_detected.description",
                defaultValue: "Configuration file \(path) is a symbolic link pointing to \(target).",
                locale: locale
            )
        case let .invalidEnvVarName(name):
            Self.localized(
                "error.invalid_env_var_name.description",
                defaultValue: "Invalid environment variable name: '\(name)'.",
                locale: locale
            )
        case let .forbiddenEnvVarOverwrite(name):
            Self.localized(
                "error.forbidden_env_var_overwrite.description",
                defaultValue: "Overwriting protected environment variable '\(name)' is not allowed.",
                locale: locale
            )
        case let .pkgSignatureInvalid(detail):
            Self.localized(
                "error.pkg_signature_invalid.description",
                defaultValue: "Homebrew installer package signature validation failed: \(detail)",
                locale: locale
            )
        case let .brewPrefixNotWritable(path):
            Self.localized(
                "error.brew_prefix_not_writable.description",
                defaultValue: "Homebrew prefix \(path) is not writable by the current user.",
                locale: locale
            )
        case let .vfoxPluginNotInstalled(plugin):
            Self.localized(
                "error.vfox_plugin_not_installed.description",
                defaultValue: "vfox plugin '\(plugin)' is not installed.",
                locale: locale
            )
        case let .planNotFoundOrExpired(planID):
            Self.localized(
                "error.plan_not_found_or_expired.description",
                defaultValue: "Action plan \(planID) was not found or has expired.",
                locale: locale
            )
        case let .invalidPlanID(raw):
            Self.localized(
                "error.invalid_plan_id.description",
                defaultValue: "Invalid action plan identifier: '\(raw)'.",
                locale: locale
            )
        case let .rateLimited(source, retryAfter):
            if let retryAfter {
                Self.localized(
                    "error.rate_limited_retry.description",
                    defaultValue: "Rate limited by \(source). Retry after \(retryAfter) seconds.",
                    locale: locale
                )
            } else {
                Self.localized(
                    "error.rate_limited.description",
                    defaultValue: "Rate limited by \(source).",
                    locale: locale
                )
            }
        case let .jsonDecodeFailed(source, detail):
            Self.localized(
                "error.json_decode_failed.description",
                defaultValue: "Failed to decode JSON from \(source): \(detail)",
                locale: locale
            )
        case let .invalidAppInstallLocation(currentPath):
            Self.localized(
                "error.invalid_app_install_location.description",
                defaultValue:
                    "CmdRack.app must be installed in /Applications or ~/Applications (current: \(currentPath)).",
                locale: locale
            )
        case let .ioError(path, detail):
            Self.localized(
                "error.io_error.description",
                defaultValue: "File I/O error at \(path): \(detail)",
                locale: locale
            )
        case let .databaseError(detail):
            Self.localized(
                "error.database_error.description",
                defaultValue: "Local database error: \(detail)",
                locale: locale
            )
        case let .networkError(detail):
            Self.localized(
                "error.network_error.description",
                defaultValue: "Network request failed: \(detail)",
                locale: locale
            )
        case let .commandFailed(command, exitCode, stderrSummary):
            Self.localized(
                "error.command_failed.description",
                defaultValue: "Command '\(command)' exited with code \(exitCode): \(stderrSummary)",
                locale: locale
            )
        }
    }

    public func localizedRecoverySuggestion(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            Self.localized(
                "error.brew_not_installed.recovery",
                defaultValue: """
                    Complete Homebrew installation in CmdRack Onboarding or install the official \
                    Apple Silicon Homebrew package.
                    """,
                locale: locale
            )
        case .vfoxNotInstalled:
            Self.localized(
                "error.vfox_not_installed.recovery",
                defaultValue: "Install vfox via CmdRack Onboarding or run 'brew install vfox'.",
                locale: locale
            )
        case .cltNotInstalled:
            Self.localized(
                "error.clt_not_installed.recovery",
                defaultValue: """
                    Run 'xcode-select --install' or trigger installation from CmdRack Onboarding \
                    and wait for completion.
                    """,
                locale: locale
            )
        case .engineBusy:
            Self.localized(
                "error.engine_busy.recovery",
                defaultValue: """
                    Wait for the current task to finish or cancel it from the terminal drawer \
                    before starting another write operation.
                    """,
                locale: locale
            )
        case .sudoRequired:
            Self.localized(
                "error.sudo_required.recovery",
                defaultValue: """
                    Run this operation interactively in CmdRack.app and authenticate when prompted \
                    in the terminal drawer.
                    """,
                locale: locale
            )
        case .proxyProtocolUnsupported:
            Self.localized(
                "error.proxy_protocol_unsupported.recovery",
                defaultValue: """
                    Switch to an HTTP or HTTPS proxy endpoint in Settings before syncing proxy \
                    configuration.
                    """,
                locale: locale
            )
        case .shellSyntaxInvalid:
            Self.localized(
                "error.shell_syntax_invalid.recovery",
                defaultValue: """
                    Review your managed environment variables and aliases; CmdRack kept your \
                    previous shell configuration untouched.
                    """,
                locale: locale
            )
        case .configSymlinkDetected:
            Self.localized(
                "error.config_symlink_detected.recovery",
                defaultValue: """
                    Confirm writing to the symlink destination in CmdRack, or copy the managed \
                    fenced block into your dotfiles manually.
                    """,
                locale: locale
            )
        case .invalidEnvVarName:
            Self.localized(
                "error.invalid_env_var_name.recovery",
                defaultValue: """
                    Use a valid POSIX identifier starting with a letter or underscore and \
                    containing only ASCII letters, digits, and underscores.
                    """,
                locale: locale
            )
        case .forbiddenEnvVarOverwrite:
            Self.localized(
                "error.forbidden_env_var_overwrite.recovery",
                defaultValue: """
                    Remove PATH, HOME, or SHELL from custom environment entries to prevent \
                    breaking Zsh startup.
                    """,
                locale: locale
            )
        case .pkgSignatureInvalid:
            Self.localized(
                "error.pkg_signature_invalid.recovery",
                defaultValue: """
                    CmdRack deleted the unverified package. Check your network proxy and retry \
                    downloading from the official Homebrew release.
                    """,
                locale: locale
            )
        case .brewPrefixNotWritable:
            Self.localized(
                "error.brew_prefix_not_writable.recovery",
                defaultValue: """
                    Fix directory ownership with an administrator account or continue in \
                    read-only diagnostic mode.
                    """,
                locale: locale
            )
        case .vfoxPluginNotInstalled:
            Self.localized(
                "error.vfox_plugin_not_installed.recovery",
                defaultValue: """
                    Add the plugin first in SDK·vfox or run 'vfox add <plugin>' before querying \
                    available versions.
                    """,
                locale: locale
            )
        case .planNotFoundOrExpired:
            Self.localized(
                "error.plan_not_found_or_expired.recovery",
                defaultValue: """
                    Generate a new action plan via CLI or MCP and open the review link within \
                    30 minutes.
                    """,
                locale: locale
            )
        case .invalidPlanID:
            Self.localized(
                "error.invalid_plan_id.recovery",
                defaultValue: """
                    Ensure the cmdrack://review-plan/<uuid> deep link contains a valid UUIDv4 \
                    plan identifier.
                    """,
                locale: locale
            )
        case .rateLimited:
            Self.localized(
                "error.rate_limited.recovery",
                defaultValue: """
                    Wait for the rate-limit window to reset or configure GITHUB_TOKEN to raise \
                    GitHub API limits.
                    """,
                locale: locale
            )
        case .jsonDecodeFailed:
            Self.localized(
                "error.json_decode_failed.recovery",
                defaultValue: """
                    Verify the upstream command output or retry syncing; check Diagnostics if \
                    the issue persists.
                    """,
                locale: locale
            )
        case .invalidAppInstallLocation:
            Self.localized(
                "error.invalid_app_install_location.recovery",
                defaultValue: """
                    Move CmdRack.app into /Applications or ~/Applications and relaunch before \
                    configuring CLI or MCP integrations.
                    """,
                locale: locale
            )
        case .ioError:
            Self.localized(
                "error.io_error.recovery",
                defaultValue: """
                    Check file permissions and available disk space at the target path, then \
                    retry.
                    """,
                locale: locale
            )
        case .databaseError:
            Self.localized(
                "error.database_error.recovery",
                defaultValue: """
                    Retry the operation; if the cache database is corrupted, rebuild the local \
                    catalog cache in Settings.
                    """,
                locale: locale
            )
        case .networkError:
            Self.localized(
                "error.network_error.recovery",
                defaultValue: """
                    Verify your internet connection or proxy settings in Settings. Local catalog \
                    search remains available offline.
                    """,
                locale: locale
            )
        case .commandFailed:
            Self.localized(
                "error.command_failed.recovery",
                defaultValue: """
                    Inspect the sanitized error summary or run the command diagnostics in \
                    CmdRack for details.
                    """,
                locale: locale
            )
        }
    }

    private static func localized(
        _ key: StaticString,
        defaultValue: String.LocalizationValue,
        locale: Locale
    ) -> String {
        String(
            localized: LocalizedStringResource(
                key,
                defaultValue: defaultValue,
                locale: locale,
                bundle: .module
            )
        )
    }
}

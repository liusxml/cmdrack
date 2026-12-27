public import Foundation

extension RackError {
    public func localizedDescription(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            Self.loc(
                "error.brew_not_installed.description",
                "Homebrew is not installed at /opt/homebrew/bin/brew.", locale)
        case .vfoxNotInstalled:
            Self.loc("error.vfox_not_installed.description", "vfox is not installed.", locale)
        case .cltNotInstalled:
            Self.loc(
                "error.clt_not_installed.description",
                "Xcode Command Line Tools are not installed.", locale)
        case let .engineBusy(engine, activeTask):
            Self.loc(
                "error.engine_busy.description",
                "Engine \(engine) is busy running \(activeTask).", locale)
        case let .sudoRequired(package):
            Self.loc(
                "error.sudo_required.description",
                "Administrator privileges are required to operate on \(package).", locale)
        case let .proxyProtocolUnsupported(scheme, target):
            Self.loc(
                "error.proxy_protocol_unsupported.description",
                "Proxy protocol '\(scheme)' is not supported by \(target).", locale)
        case let .shellSyntaxInvalid(stderr):
            Self.loc(
                "error.shell_syntax_invalid.description",
                "Zsh syntax validation failed: \(stderr)", locale)
        case let .configSymlinkDetected(path, target):
            Self.loc(
                "error.config_symlink_detected.description",
                "Configuration file \(path) is a symbolic link pointing to \(target).", locale)
        case let .invalidEnvVarName(name):
            Self.loc(
                "error.invalid_env_var_name.description",
                "Invalid environment variable name: '\(name)'.", locale)
        case let .forbiddenEnvVarOverwrite(name):
            Self.loc(
                "error.forbidden_env_var_overwrite.description",
                "Overwriting protected environment variable '\(name)' is not allowed.", locale)
        case let .pkgSignatureInvalid(detail):
            Self.loc(
                "error.pkg_signature_invalid.description",
                "Homebrew installer package signature validation failed: \(detail)", locale)
        case let .brewPrefixNotWritable(path):
            Self.loc(
                "error.brew_prefix_not_writable.description",
                "Homebrew prefix \(path) is not writable by the current user.", locale)
        case let .vfoxPluginNotInstalled(plugin):
            Self.loc(
                "error.vfox_plugin_not_installed.description",
                "vfox plugin '\(plugin)' is not installed.", locale)
        case let .planNotFoundOrExpired(planID):
            Self.loc(
                "error.plan_not_found_or_expired.description",
                "Action plan \(planID) was not found or has expired.", locale)
        case let .invalidPlanID(raw):
            Self.loc(
                "error.invalid_plan_id.description",
                "Invalid action plan identifier: '\(raw)'.", locale)
        case let .rateLimited(source, retryAfter):
            if let retryAfter {
                Self.loc(
                    "error.rate_limited_retry.description",
                    "Rate limited by \(source). Retry after \(retryAfter) seconds.", locale)
            } else {
                Self.loc("error.rate_limited.description", "Rate limited by \(source).", locale)
            }
        case let .jsonDecodeFailed(source, detail):
            Self.loc(
                "error.json_decode_failed.description",
                "Failed to decode JSON from \(source): \(detail)", locale)
        case let .invalidAppInstallLocation(currentPath):
            Self.loc(
                "error.invalid_app_install_location.description",
                "CmdRack.app must be installed in /Applications or ~/Applications (current: \(currentPath)).",
                locale)
        case let .ioError(path, detail):
            Self.loc("error.io_error.description", "File I/O error at \(path): \(detail)", locale)
        case let .databaseError(detail):
            Self.loc("error.database_error.description", "Local database error: \(detail)", locale)
        case let .networkError(detail):
            Self.loc("error.network_error.description", "Network request failed: \(detail)", locale)
        case let .commandFailed(command, exitCode, stderrSummary):
            Self.loc(
                "error.command_failed.description",
                "Command '\(command)' exited with code \(exitCode): \(stderrSummary)", locale)
        }
    }

    public func localizedRecoverySuggestion(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            Self.loc(
                "error.brew_not_installed.recovery",
                "Complete Homebrew installation in CmdRack Onboarding or install the official Apple Silicon Homebrew package.",
                locale)
        case .vfoxNotInstalled:
            Self.loc(
                "error.vfox_not_installed.recovery",
                "Install vfox via CmdRack Onboarding or run 'brew install vfox'.", locale)
        case .cltNotInstalled:
            Self.loc(
                "error.clt_not_installed.recovery",
                "Run 'xcode-select --install' or trigger installation from CmdRack Onboarding and wait for completion.",
                locale)
        case .engineBusy:
            Self.loc(
                "error.engine_busy.recovery",
                "Wait for the current task to finish or cancel it from the terminal drawer before starting another write operation.",
                locale)
        case .sudoRequired:
            Self.loc(
                "error.sudo_required.recovery",
                "Run this operation interactively in CmdRack.app and authenticate when prompted in the terminal drawer.",
                locale)
        case .proxyProtocolUnsupported:
            Self.loc(
                "error.proxy_protocol_unsupported.recovery",
                "Switch to an HTTP or HTTPS proxy endpoint in Settings before syncing proxy configuration.",
                locale)
        case .shellSyntaxInvalid:
            Self.loc(
                "error.shell_syntax_invalid.recovery",
                "Review your managed environment variables and aliases; CmdRack kept your previous shell configuration untouched.",
                locale)
        case .configSymlinkDetected:
            Self.loc(
                "error.config_symlink_detected.recovery",
                "Confirm writing to the symlink destination in CmdRack, or copy the managed fenced block into your dotfiles manually.",
                locale)
        case .invalidEnvVarName:
            Self.loc(
                "error.invalid_env_var_name.recovery",
                "Use a valid POSIX identifier starting with a letter or underscore and containing only ASCII letters, digits, and underscores.",
                locale)
        case .forbiddenEnvVarOverwrite:
            Self.loc(
                "error.forbidden_env_var_overwrite.recovery",
                "Remove PATH, HOME, or SHELL from custom environment entries to prevent breaking Zsh startup.",
                locale)
        case .pkgSignatureInvalid:
            Self.loc(
                "error.pkg_signature_invalid.recovery",
                "CmdRack deleted the unverified package. Check your network proxy and retry downloading from the official Homebrew release.",
                locale)
        case .brewPrefixNotWritable:
            Self.loc(
                "error.brew_prefix_not_writable.recovery",
                "Fix directory ownership with an administrator account or continue in read-only diagnostic mode.",
                locale)
        case .vfoxPluginNotInstalled:
            Self.loc(
                "error.vfox_plugin_not_installed.recovery",
                "Add the plugin first in SDK·vfox or run 'vfox add <plugin>' before querying available versions.",
                locale)
        case .planNotFoundOrExpired:
            Self.loc(
                "error.plan_not_found_or_expired.recovery",
                "Generate a new action plan via CLI or MCP and open the review link within 30 minutes.",
                locale)
        case .invalidPlanID:
            Self.loc(
                "error.invalid_plan_id.recovery",
                "Ensure the cmdrack://review-plan/<uuid> deep link contains a valid UUIDv4 plan identifier.",
                locale)
        case .rateLimited:
            Self.loc(
                "error.rate_limited.recovery",
                "Wait for the rate-limit window to reset or configure GITHUB_TOKEN to raise GitHub API limits.",
                locale)
        case .jsonDecodeFailed:
            Self.loc(
                "error.json_decode_failed.recovery",
                "Verify the upstream command output or retry syncing; check Diagnostics if the issue persists.",
                locale)
        case .invalidAppInstallLocation:
            Self.loc(
                "error.invalid_app_install_location.recovery",
                "Move CmdRack.app into /Applications or ~/Applications and relaunch before configuring CLI or MCP integrations.",
                locale)
        case let .ioError(path, detail):
            HomebrewWritePermissionReport.isAppManagementPermissionDenied(path: path, detail: detail)
                ? Self.loc(
                    "error.app_management_tcc.recovery",
                    "Grant App Management permission (kTCCServiceSystemPolicyAppBundles) to CmdRack in System Settings → Privacy & Security → App Management, then retry.",
                    locale)
                : Self.loc(
                    "error.io_error.recovery",
                    "Check file permissions and available disk space at the target path, then retry.",
                    locale)
        case .databaseError:
            Self.loc(
                "error.database_error.recovery",
                "Retry the operation; if the cache database is corrupted, rebuild the local catalog cache in Settings.",
                locale)
        case .networkError:
            Self.loc(
                "error.network_error.recovery",
                "Verify your internet connection or proxy settings in Settings. Local catalog search remains available offline.",
                locale)
        case let .commandFailed(command, _, stderrSummary):
            HomebrewWritePermissionReport.isAppManagementPermissionDenied(path: command, detail: stderrSummary)
                ? Self.loc(
                    "error.app_management_tcc.recovery",
                    "Grant App Management permission (kTCCServiceSystemPolicyAppBundles) to CmdRack in System Settings → Privacy & Security → App Management, then retry.",
                    locale)
                : Self.loc(
                    "error.command_failed.recovery",
                    "Inspect the sanitized error summary or run the command diagnostics in CmdRack for details.",
                    locale)
        }
    }

    private static func loc(
        _ key: StaticString,
        _ defaultValue: String.LocalizationValue,
        _ locale: Locale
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

public import Foundation

extension RackError {
    public func localizedDescription(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.brew_not_installed.description",
                    defaultValue: "Homebrew is not installed at /opt/homebrew/bin/brew.",
                    locale: locale, bundle: .module
                )
            )
        case .vfoxNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.vfox_not_installed.description",
                    defaultValue: "vfox is not installed.",
                    locale: locale, bundle: .module
                )
            )
        case .cltNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.clt_not_installed.description",
                    defaultValue: "Xcode Command Line Tools are not installed.",
                    locale: locale, bundle: .module
                )
            )
        case let .engineBusy(engine, activeTask):
            String(
                localized: LocalizedStringResource(
                    "error.engine_busy.description",
                    defaultValue: "Engine \(engine) is busy running \(activeTask).",
                    locale: locale, bundle: .module
                )
            )
        case let .sudoRequired(package):
            String(
                localized: LocalizedStringResource(
                    "error.sudo_required.description",
                    defaultValue: "Administrator privileges are required to operate on \(package).",
                    locale: locale, bundle: .module
                )
            )
        case let .proxyProtocolUnsupported(scheme, target):
            String(
                localized: LocalizedStringResource(
                    "error.proxy_protocol_unsupported.description",
                    defaultValue: "Proxy protocol '\(scheme)' is not supported by \(target).",
                    locale: locale, bundle: .module
                )
            )
        case let .shellSyntaxInvalid(stderr):
            String(
                localized: LocalizedStringResource(
                    "error.shell_syntax_invalid.description",
                    defaultValue: "Zsh syntax validation failed: \(stderr)",
                    locale: locale, bundle: .module
                )
            )
        case let .configSymlinkDetected(path, target):
            String(
                localized: LocalizedStringResource(
                    "error.config_symlink_detected.description",
                    defaultValue: "Configuration file \(path) is a symbolic link pointing to \(target).",
                    locale: locale, bundle: .module
                )
            )
        case let .invalidEnvVarName(name):
            String(
                localized: LocalizedStringResource(
                    "error.invalid_env_var_name.description",
                    defaultValue: "Invalid environment variable name: '\(name)'.",
                    locale: locale, bundle: .module
                )
            )
        case let .forbiddenEnvVarOverwrite(name):
            String(
                localized: LocalizedStringResource(
                    "error.forbidden_env_var_overwrite.description",
                    defaultValue: "Overwriting protected environment variable '\(name)' is not allowed.",
                    locale: locale, bundle: .module
                )
            )
        case let .pkgSignatureInvalid(detail):
            String(
                localized: LocalizedStringResource(
                    "error.pkg_signature_invalid.description",
                    defaultValue: "Homebrew installer package signature validation failed: \(detail)",
                    locale: locale, bundle: .module
                )
            )
        case let .brewPrefixNotWritable(path):
            String(
                localized: LocalizedStringResource(
                    "error.brew_prefix_not_writable.description",
                    defaultValue: "Homebrew prefix \(path) is not writable by the current user.",
                    locale: locale, bundle: .module
                )
            )
        case let .vfoxPluginNotInstalled(plugin):
            String(
                localized: LocalizedStringResource(
                    "error.vfox_plugin_not_installed.description",
                    defaultValue: "vfox plugin '\(plugin)' is not installed.",
                    locale: locale, bundle: .module
                )
            )
        case let .planNotFoundOrExpired(planID):
            String(
                localized: LocalizedStringResource(
                    "error.plan_not_found_or_expired.description",
                    defaultValue: "Action plan \(planID) was not found or has expired.",
                    locale: locale, bundle: .module
                )
            )
        case let .invalidPlanID(raw):
            String(
                localized: LocalizedStringResource(
                    "error.invalid_plan_id.description",
                    defaultValue: "Invalid action plan identifier: '\(raw)'.",
                    locale: locale, bundle: .module
                )
            )
        case let .rateLimited(source, retryAfter):
            if let retryAfter {
                String(
                    localized: LocalizedStringResource(
                        "error.rate_limited_retry.description",
                        defaultValue: "Rate limited by \(source). Retry after \(retryAfter) seconds.",
                        locale: locale, bundle: .module
                    )
                )
            } else {
                String(
                    localized: LocalizedStringResource(
                        "error.rate_limited.description",
                        defaultValue: "Rate limited by \(source).",
                        locale: locale, bundle: .module
                    )
                )
            }
        case let .jsonDecodeFailed(source, detail):
            String(
                localized: LocalizedStringResource(
                    "error.json_decode_failed.description",
                    defaultValue: "Failed to decode JSON from \(source): \(detail)",
                    locale: locale, bundle: .module
                )
            )
        case let .invalidAppInstallLocation(currentPath):
            String(
                localized: LocalizedStringResource(
                    "error.invalid_app_install_location.description",
                    defaultValue:
                        "CmdRack.app must be installed in /Applications or ~/Applications (current: \(currentPath)).",
                    locale: locale, bundle: .module
                )
            )
        case let .ioError(path, detail):
            String(
                localized: LocalizedStringResource(
                    "error.io_error.description",
                    defaultValue: "File I/O error at \(path): \(detail)",
                    locale: locale, bundle: .module
                )
            )
        case let .databaseError(detail):
            String(
                localized: LocalizedStringResource(
                    "error.database_error.description",
                    defaultValue: "Local database error: \(detail)",
                    locale: locale, bundle: .module
                )
            )
        case let .networkError(detail):
            String(
                localized: LocalizedStringResource(
                    "error.network_error.description",
                    defaultValue: "Network request failed: \(detail)",
                    locale: locale, bundle: .module
                )
            )
        case let .commandFailed(command, exitCode, stderrSummary):
            String(
                localized: LocalizedStringResource(
                    "error.command_failed.description",
                    defaultValue: "Command '\(command)' exited with code \(exitCode): \(stderrSummary)",
                    locale: locale, bundle: .module
                )
            )
        }
    }

    public func localizedRecoverySuggestion(locale: Locale = .current) -> String {
        switch self {
        case .brewNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.brew_not_installed.recovery",
                    defaultValue:
                        "Complete Homebrew installation in CmdRack Onboarding or install the official Apple Silicon Homebrew package.",
                    locale: locale, bundle: .module
                )
            )
        case .vfoxNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.vfox_not_installed.recovery",
                    defaultValue: "Install vfox via CmdRack Onboarding or run 'brew install vfox'.",
                    locale: locale, bundle: .module
                )
            )
        case .cltNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.clt_not_installed.recovery",
                    defaultValue:
                        "Run 'xcode-select --install' or trigger installation from CmdRack Onboarding and wait for completion.",
                    locale: locale, bundle: .module
                )
            )
        case .engineBusy:
            String(
                localized: LocalizedStringResource(
                    "error.engine_busy.recovery",
                    defaultValue:
                        "Wait for the current task to finish or cancel it from the terminal drawer before starting another write operation.",
                    locale: locale, bundle: .module
                )
            )
        case .sudoRequired:
            String(
                localized: LocalizedStringResource(
                    "error.sudo_required.recovery",
                    defaultValue:
                        "Run this operation interactively in CmdRack.app and authenticate when prompted in the terminal drawer.",
                    locale: locale, bundle: .module
                )
            )
        case .proxyProtocolUnsupported:
            String(
                localized: LocalizedStringResource(
                    "error.proxy_protocol_unsupported.recovery",
                    defaultValue:
                        "Switch to an HTTP or HTTPS proxy endpoint in Settings before syncing proxy configuration.",
                    locale: locale, bundle: .module
                )
            )
        case .shellSyntaxInvalid:
            String(
                localized: LocalizedStringResource(
                    "error.shell_syntax_invalid.recovery",
                    defaultValue:
                        "Review your managed environment variables and aliases; CmdRack kept your previous shell configuration untouched.",
                    locale: locale, bundle: .module
                )
            )
        case .configSymlinkDetected:
            String(
                localized: LocalizedStringResource(
                    "error.config_symlink_detected.recovery",
                    defaultValue:
                        "Confirm writing to the symlink destination in CmdRack, or copy the managed fenced block into your dotfiles manually.",
                    locale: locale, bundle: .module
                )
            )
        case .invalidEnvVarName:
            String(
                localized: LocalizedStringResource(
                    "error.invalid_env_var_name.recovery",
                    defaultValue:
                        "Use a valid POSIX identifier starting with a letter or underscore and containing only ASCII letters, digits, and underscores.",
                    locale: locale, bundle: .module
                )
            )
        case .forbiddenEnvVarOverwrite:
            String(
                localized: LocalizedStringResource(
                    "error.forbidden_env_var_overwrite.recovery",
                    defaultValue:
                        "Remove PATH, HOME, or SHELL from custom environment entries to prevent breaking Zsh startup.",
                    locale: locale, bundle: .module
                )
            )
        case .pkgSignatureInvalid:
            String(
                localized: LocalizedStringResource(
                    "error.pkg_signature_invalid.recovery",
                    defaultValue:
                        "CmdRack deleted the unverified package. Check your network proxy and retry downloading from the official Homebrew release.",
                    locale: locale, bundle: .module
                )
            )
        case .brewPrefixNotWritable:
            String(
                localized: LocalizedStringResource(
                    "error.brew_prefix_not_writable.recovery",
                    defaultValue:
                        "Fix directory ownership with an administrator account or continue in read-only diagnostic mode.",
                    locale: locale, bundle: .module
                )
            )
        case .vfoxPluginNotInstalled:
            String(
                localized: LocalizedStringResource(
                    "error.vfox_plugin_not_installed.recovery",
                    defaultValue:
                        "Add the plugin first in SDK·vfox or run 'vfox add <plugin>' before querying available versions.",
                    locale: locale, bundle: .module
                )
            )
        case .planNotFoundOrExpired:
            String(
                localized: LocalizedStringResource(
                    "error.plan_not_found_or_expired.recovery",
                    defaultValue:
                        "Generate a new action plan via CLI or MCP and open the review link within 30 minutes.",
                    locale: locale, bundle: .module
                )
            )
        case .invalidPlanID:
            String(
                localized: LocalizedStringResource(
                    "error.invalid_plan_id.recovery",
                    defaultValue:
                        "Ensure the cmdrack://review-plan/<uuid> deep link contains a valid UUIDv4 plan identifier.",
                    locale: locale, bundle: .module
                )
            )
        case .rateLimited:
            String(
                localized: LocalizedStringResource(
                    "error.rate_limited.recovery",
                    defaultValue:
                        "Wait for the rate-limit window to reset or configure GITHUB_TOKEN to raise GitHub API limits.",
                    locale: locale, bundle: .module
                )
            )
        case .jsonDecodeFailed:
            String(
                localized: LocalizedStringResource(
                    "error.json_decode_failed.recovery",
                    defaultValue:
                        "Verify the upstream command output or retry syncing; check Diagnostics if the issue persists.",
                    locale: locale, bundle: .module
                )
            )
        case .invalidAppInstallLocation:
            String(
                localized: LocalizedStringResource(
                    "error.invalid_app_install_location.recovery",
                    defaultValue:
                        "Move CmdRack.app into /Applications or ~/Applications and relaunch before configuring CLI or MCP integrations.",
                    locale: locale, bundle: .module
                )
            )
        case let .ioError(path, detail):
            HomebrewWritePermissionReport.isAppManagementPermissionDenied(path: path, detail: detail)
                ? String(
                    localized: LocalizedStringResource(
                        "error.app_management_tcc.recovery",
                        defaultValue:
                            "Grant App Management permission (kTCCServiceSystemPolicyAppBundles) to CmdRack in System Settings → Privacy & Security → App Management, then retry.",
                        locale: locale, bundle: .module
                    )
                )
                : String(
                    localized: LocalizedStringResource(
                        "error.io_error.recovery",
                        defaultValue: "Check file permissions and available disk space at the target path, then retry.",
                        locale: locale, bundle: .module
                    )
                )
        case .databaseError:
            String(
                localized: LocalizedStringResource(
                    "error.database_error.recovery",
                    defaultValue:
                        "Retry the operation; if the cache database is corrupted, rebuild the local catalog cache in Settings.",
                    locale: locale, bundle: .module
                )
            )
        case .networkError:
            String(
                localized: LocalizedStringResource(
                    "error.network_error.recovery",
                    defaultValue:
                        "Verify your internet connection or proxy settings in Settings. Local catalog search remains available offline.",
                    locale: locale, bundle: .module
                )
            )
        case let .commandFailed(command, _, stderrSummary):
            HomebrewWritePermissionReport.isAppManagementPermissionDenied(path: command, detail: stderrSummary)
                ? String(
                    localized: LocalizedStringResource(
                        "error.app_management_tcc.recovery",
                        defaultValue:
                            "Grant App Management permission (kTCCServiceSystemPolicyAppBundles) to CmdRack in System Settings → Privacy & Security → App Management, then retry.",
                        locale: locale, bundle: .module
                    )
                )
                : String(
                    localized: LocalizedStringResource(
                        "error.command_failed.recovery",
                        defaultValue:
                            "Inspect the sanitized error summary or run the command diagnostics in CmdRack for details.",
                        locale: locale, bundle: .module
                    )
                )
        }
    }
}

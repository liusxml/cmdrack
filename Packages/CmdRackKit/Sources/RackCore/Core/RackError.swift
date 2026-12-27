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
}

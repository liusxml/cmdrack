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

    public var errorDescription: String? {
        switch self {
        case .brewNotInstalled:
            String(
                localized: "error.brew_not_installed.description",
                defaultValue: "Homebrew is not installed at /opt/homebrew/bin/brew.",
                bundle: .module
            )
        case .vfoxNotInstalled:
            String(
                localized: "error.vfox_not_installed.description",
                defaultValue: "vfox is not installed.",
                bundle: .module
            )
        case .cltNotInstalled:
            "Xcode Command Line Tools are not installed."
        case let .engineBusy(engine, activeTask):
            "Engine \(engine) is busy running \(activeTask)."
        case let .sudoRequired(package):
            "Administrator privileges are required for \(package)."
        case let .proxyProtocolUnsupported(scheme, target):
            "Proxy scheme '\(scheme)' is not supported by \(target)."
        case let .shellSyntaxInvalid(stderr):
            "Zsh syntax validation failed: \(stderr)"
        case let .configSymlinkDetected(path, target):
            "Configuration file \(path) is a symbolic link pointing to \(target)."
        case let .invalidEnvVarName(name):
            "Invalid environment variable name: \(name)."
        case let .forbiddenEnvVarOverwrite(name):
            "Overwriting protected environment variable \(name) is not allowed."
        case let .pkgSignatureInvalid(detail):
            "Homebrew installer package signature validation failed: \(detail)"
        case let .brewPrefixNotWritable(path):
            "Homebrew prefix \(path) is not writable by the current user."
        case let .vfoxPluginNotInstalled(plugin):
            "vfox plugin '\(plugin)' is not installed."
        case let .planNotFoundOrExpired(planID):
            "Action plan \(planID) was not found or has expired."
        case let .invalidPlanID(raw):
            "Invalid action plan identifier: \(raw)."
        case let .rateLimited(source, retryAfter):
            if let retryAfter {
                "Rate limited by \(source). Retry after \(retryAfter)s."
            } else {
                "Rate limited by \(source)."
            }
        case let .jsonDecodeFailed(source, detail):
            "Failed to decode JSON from \(source): \(detail)"
        case let .invalidAppInstallLocation(currentPath):
            "CmdRack.app must be installed in /Applications or ~/Applications (current: \(currentPath))."
        case let .ioError(path, detail):
            "I/O error at \(path): \(detail)"
        case let .databaseError(detail):
            "Database error: \(detail)"
        case let .networkError(detail):
            "Network error: \(detail)"
        case let .commandFailed(command, exitCode, stderrSummary):
            "Command '\(command)' exited with code \(exitCode): \(stderrSummary)"
        }
    }
}

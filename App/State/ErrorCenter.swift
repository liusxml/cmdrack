import AppKit
import Foundation
import Observation
import RackCore
import SwiftUI

enum ErrorRecoveryActionKind: Equatable, Sendable {
    case openSettings
    case openOnboarding
    case openTerminalDrawer
    case openSection(SidebarSection)
    case retry

    var buttonTitle: String {
        switch self {
        case .openSettings:
            String(localized: "error.action.open_settings", defaultValue: "Open Settings")
        case .openOnboarding:
            String(localized: "error.action.open_onboarding", defaultValue: "Open Setup Wizard")
        case .openTerminalDrawer:
            String(localized: "error.action.open_terminal", defaultValue: "Show Terminal")
        case let .openSection(section):
            section.title
        case .retry:
            String(localized: "error.action.retry", defaultValue: "Retry")
        }
    }

    var systemImage: String {
        switch self {
        case .openSettings:
            "gearshape"
        case .openOnboarding:
            "wand.and.stars"
        case .openTerminalDrawer:
            "terminal"
        case let .openSection(section):
            section.systemImage
        case .retry:
            "arrow.clockwise"
        }
    }
}

struct PresentedError: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let description: String
    let recoverySuggestion: String
    let diagnosticDetail: String
    let errorCode: String
    let correlationID: UUID
    let primaryAction: ErrorRecoveryActionKind?
    let hasRetryAction: Bool
    let occurredAt: Date
}

@Observable
@MainActor
final class ErrorCenter {
    private static let maxRecentErrors = 20

    var currentError: PresentedError?
    private(set) var recentErrors: [PresentedError] = []

    private var retryHandlers: [UUID: @MainActor () async -> Void] = [:]
    private let logger: DiagnosticsLogger

    init(logger: DiagnosticsLogger = DiagnosticsLogger(processRole: .gui, category: "error-center")) {
        self.logger = logger
    }

    func present(
        _ error: RackError,
        context: String? = nil,
        correlationID: UUID = UUID(),
        retryAction: (@MainActor () async -> Void)? = nil
    ) {
        let occurredAt = Date()
        let redactedContext = context.map { CredentialRedactor.redact($0) }
        let title = Self.title(for: error)
        let description = CredentialRedactor.redact(error.localizedDescription())
        let recovery = CredentialRedactor.redact(error.localizedRecoverySuggestion())
        let diagnosticDetail = Self.buildSanitizedDiagnosticDetail(
            errorCode: error.code,
            context: redactedContext,
            correlationID: correlationID,
            occurredAt: occurredAt,
            rawDetail: description
        )
        let primaryAction = Self.recommendedAction(for: error)

        let entryID = UUID()
        let presented = PresentedError(
            id: entryID,
            title: title,
            description: description,
            recoverySuggestion: recovery,
            diagnosticDetail: diagnosticDetail,
            errorCode: error.code,
            correlationID: correlationID,
            primaryAction: primaryAction,
            hasRetryAction: retryAction != nil,
            occurredAt: occurredAt
        )

        if let retryAction {
            retryHandlers[entryID] = retryAction
        }

        currentError = presented
        record(presented)

        let scopedLogger = logger.withCorrelationID(correlationID, category: "error-center")
        scopedLogger.error("Presented RackError[\(error.code)] (\(redactedContext ?? "general")): \(description)")
    }

    func present(
        error: any Error,
        context: String? = nil,
        correlationID: UUID = UUID(),
        retryAction: (@MainActor () async -> Void)? = nil
    ) {
        if let rackError = error as? RackError {
            present(rackError, context: context, correlationID: correlationID, retryAction: retryAction)
            return
        }

        let occurredAt = Date()
        let redactedContext = context.map { CredentialRedactor.redact($0) }
        let redactedMessage = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(error.localizedDescription),
            maxLength: 400
        )
        let title = String(localized: "error.title.unexpected", defaultValue: "Operation Failed")
        let recovery = String(
            localized: "error.recovery.unexpected",
            defaultValue: "Review the sanitized diagnostic details below and retry the operation."
        )
        let diagnosticDetail = Self.buildSanitizedDiagnosticDetail(
            errorCode: "unexpected_error",
            context: redactedContext,
            correlationID: correlationID,
            occurredAt: occurredAt,
            rawDetail: redactedMessage
        )

        let entryID = UUID()
        let presented = PresentedError(
            id: entryID,
            title: title,
            description: redactedMessage.isEmpty ? title : redactedMessage,
            recoverySuggestion: recovery,
            diagnosticDetail: diagnosticDetail,
            errorCode: "unexpected_error",
            correlationID: correlationID,
            primaryAction: retryAction != nil ? .retry : nil,
            hasRetryAction: retryAction != nil,
            occurredAt: occurredAt
        )

        if let retryAction {
            retryHandlers[entryID] = retryAction
        }

        currentError = presented
        record(presented)

        let scopedLogger = logger.withCorrelationID(correlationID, category: "error-center")
        scopedLogger.error("Presented unexpected error (\(redactedContext ?? "general")): \(redactedMessage)")
    }

    func performRetry(for errorID: UUID) async {
        guard let handler = retryHandlers.removeValue(forKey: errorID) else {
            return
        }
        if currentError?.id == errorID {
            currentError = nil
        }
        await handler()
    }

    func dismiss() {
        if let id = currentError?.id {
            retryHandlers.removeValue(forKey: id)
        }
        currentError = nil
    }

    func copyDiagnosticSummary(for presented: PresentedError) {
        let lines = [
            "CmdRack Error Report",
            "Title: \(presented.title)",
            "Code: \(presented.errorCode)",
            "Correlation ID: \(presented.correlationID.uuidString.lowercased())",
            "Description: \(presented.description)",
            "Recovery: \(presented.recoverySuggestion)",
            "Details:",
            presented.diagnosticDetail,
        ]
        let payload = CredentialRedactor.redact(lines.joined(separator: "\n"))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }

    // MARK: - Private Mapping Helpers

    private func record(_ error: PresentedError) {
        recentErrors.insert(error, at: 0)
        if recentErrors.count > Self.maxRecentErrors {
            let overflow = recentErrors.suffix(from: Self.maxRecentErrors)
            for stale in overflow {
                retryHandlers.removeValue(forKey: stale.id)
            }
            recentErrors.removeSubrange(Self.maxRecentErrors...)
        }
    }

    private static func title(for error: RackError) -> String {
        switch error {
        case .brewNotInstalled, .vfoxNotInstalled, .cltNotInstalled, .brewPrefixNotWritable:
            String(localized: "error.title.environment_missing", defaultValue: "Environment Setup Required")
        case .engineBusy:
            String(localized: "error.title.engine_busy", defaultValue: "Another Task Is Running")
        case .sudoRequired:
            String(localized: "error.title.elevation_required", defaultValue: "Administrator Authentication Required")
        case .proxyProtocolUnsupported:
            String(localized: "error.title.proxy_unsupported", defaultValue: "Unsupported Proxy Protocol")
        case .shellSyntaxInvalid, .configSymlinkDetected, .invalidEnvVarName, .forbiddenEnvVarOverwrite:
            String(localized: "error.title.shell_config", defaultValue: "Shell Configuration Check Failed")
        case .pkgSignatureInvalid:
            String(localized: "error.title.pkg_signature", defaultValue: "Installer Verification Failed")
        case .vfoxPluginNotInstalled:
            String(localized: "error.title.vfox_plugin", defaultValue: "vfox Plugin Required")
        case .planNotFoundOrExpired, .invalidPlanID:
            String(localized: "error.title.plan_review", defaultValue: "Action Plan Unavailable")
        case .rateLimited:
            String(localized: "error.title.rate_limited", defaultValue: "Upstream Rate Limit Reached")
        case .invalidAppInstallLocation:
            String(localized: "error.title.install_location", defaultValue: "Unsupported App Location")
        case .networkError:
            String(localized: "error.title.network", defaultValue: "Network Request Failed")
        case .databaseError:
            String(localized: "error.title.database", defaultValue: "Local Storage Error")
        case .ioError:
            String(localized: "error.title.io", defaultValue: "File System Error")
        case .jsonDecodeFailed:
            String(localized: "error.title.decode", defaultValue: "Data Decoding Failed")
        case .commandFailed:
            String(localized: "error.title.command_failed", defaultValue: "Command Execution Failed")
        }
    }

    private static func recommendedAction(for error: RackError) -> ErrorRecoveryActionKind? {
        switch error {
        case .brewNotInstalled, .vfoxNotInstalled, .cltNotInstalled, .brewPrefixNotWritable, .pkgSignatureInvalid:
            .openOnboarding
        case .proxyProtocolUnsupported, .networkError, .databaseError:
            .openSettings
        case .engineBusy, .sudoRequired:
            .openTerminalDrawer
        case .vfoxPluginNotInstalled:
            .openSection(.vfox)
        case .shellSyntaxInvalid, .configSymlinkDetected, .invalidEnvVarName, .forbiddenEnvVarOverwrite:
            .openSection(.terminal)
        case .invalidAppInstallLocation:
            .openSection(.aiMCP)
        case .planNotFoundOrExpired, .invalidPlanID, .rateLimited, .jsonDecodeFailed, .ioError, .commandFailed:
            nil
        }
    }

    private static func buildSanitizedDiagnosticDetail(
        errorCode: String,
        context: String?,
        correlationID: UUID,
        occurredAt: Date,
        rawDetail: String
    ) -> String {
        let isoTimestamp = ISO8601DateFormatter().string(from: occurredAt)
        var lines = [
            "error_code: \(errorCode)",
            "correlation_id: \(correlationID.uuidString.lowercased())",
            "timestamp: \(isoTimestamp)",
        ]
        if let context, !context.isEmpty {
            lines.append("context: \(context)")
        }
        lines.append("detail: \(CredentialRedactor.redact(rawDetail))")
        return lines.joined(separator: "\n")
    }
}

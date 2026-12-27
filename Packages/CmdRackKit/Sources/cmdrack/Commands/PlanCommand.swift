import ArgumentParser
import Foundation
import RackCore

extension ReadOnlyOperations {

    // MARK: 4. Action Planning (`plan` / `rack_plan_action`)

    static func createActionPlan(
        context: ReadOnlyRuntimeContext,
        actionRaw: String,
        targets: [String],
        version: String?,
        projectPath: String?,
        source: PlanSource,
        now: Date = Date()
    ) throws -> (payload: PlanPayload, envelope: EncodedEnvelopeResult) {
        try createActionPlan(
            catalogStore: context.catalogStore,
            planStore: context.planStore,
            runtimeGuardrail: context.runtimeGuardrail,
            catalogReady: context.databaseManager.isCatalogReady,
            correlationID: context.correlationID,
            actionRaw: actionRaw,
            targets: targets,
            version: version,
            projectPath: projectPath,
            source: source,
            now: now
        )
    }

    static func createActionPlan(
        catalogStore: CatalogStore,
        planStore: PlanStore,
        runtimeGuardrail: RuntimeGuardrail,
        catalogReady: Bool,
        correlationID: UUID,
        actionRaw: String,
        targets: [String],
        version: String?,
        projectPath: String?,
        source: PlanSource,
        now: Date = Date()
    ) throws -> (payload: PlanPayload, envelope: EncodedEnvelopeResult) {
        let action = try parseActionKind(actionRaw)
        guard !targets.isEmpty else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "At least one target package or SDK name is required.",
                recovery: "Pass one or more valid targets (e.g. --target jq or --target node@22)."
            )
        }

        for rawTarget in targets {
            guard PlanOperation.isValidTarget(rawTarget) else {
                let sanitized = CredentialRedactor.sanitizeUntrustedText(rawTarget, maxLength: 60)
                throw CLIValidationFailure(
                    code: "invalid_target",
                    message: "Invalid target identifier '\(sanitized)'.",
                    recovery:
                        "Targets must match ^[A-Za-z0-9._@/+:-]+$, must not start with '-', and must not contain '..'."
                )
            }
        }

        let normalizedVersion: String?
        if let rawVersion = version {
            let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedVersion = nil
            } else {
                guard PlanOperation.isValidTarget(trimmed) else {
                    throw CLIValidationFailure(
                        code: "invalid_arguments",
                        message: "Invalid version string.",
                        recovery: "Provide a clean version identifier such as 22.14.0 or 3.13."
                    )
                }
                normalizedVersion = trimmed
            }
        } else {
            normalizedVersion = nil
        }

        let normalizedProjectPath: String?
        if let rawProject = projectPath {
            let trimmed = rawProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedProjectPath = nil
            } else {
                guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
                    throw CLIValidationFailure(
                        code: "invalid_arguments",
                        message: "Project path contains forbidden control characters.",
                        recovery: "Pass a valid local filesystem directory path."
                    )
                }
                normalizedProjectPath = trimmed
            }
        } else {
            normalizedProjectPath = nil
        }

        var operations: [PlanOperation] = []
        var suggestedCommands: [String] = []
        var redirects: [GuardrailRedirectSummary] = []

        for rawTarget in targets {
            let classification = try runtimeGuardrail.classify(
                formulaToken: rawTarget,
                isDirectUserRequest: true
            )

            if action == .switchSDK {
                let pluginName = classification.vfoxPlugin ?? rawTarget
                let effectiveVersion = normalizedVersion ?? classification.suggestedVersion
                let operation = PlanOperation(
                    engine: .vfox,
                    action: .switchSDK,
                    target: pluginName,
                    version: effectiveVersion,
                    projectPath: normalizedProjectPath
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: false)
                )
                continue
            }

            if classification.shouldRedirectToVfox, let pluginName = classification.vfoxPlugin {
                let effectiveVersion = normalizedVersion ?? classification.suggestedVersion
                if action == .uninstall {
                    guard let concreteVersion = effectiveVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                        !concreteVersion.isEmpty,
                        concreteVersion.lowercased() != "latest"
                    else {
                        throw CLIValidationFailure(
                            code: "invalid_arguments",
                            message:
                                "vfox uninstall requires an explicit concrete version (cannot be omitted or 'latest').",
                            recovery: "Pass --version <x.y.z> or <plugin>@<x.y.z> for an installed SDK version."
                        )
                    }
                }
                let operation = PlanOperation(
                    engine: .vfox,
                    action: action,
                    target: pluginName,
                    version: effectiveVersion,
                    projectPath: normalizedProjectPath
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: false)
                )
                redirects.append(
                    GuardrailRedirectSummary(
                        requestedTarget: rawTarget,
                        owner: .vfox,
                        vfoxPlugin: pluginName,
                        reason: classification.reason,
                        guidance: "Routed language runtime '\(rawTarget)' to vfox plugin '\(pluginName)'."
                    )
                )
            } else {
                let resolvedPackageKind = resolveBrewPackageKind(
                    for: rawTarget,
                    action: action,
                    catalogStore: catalogStore
                )
                let operation = PlanOperation(
                    engine: .brew,
                    action: action,
                    target: rawTarget,
                    version: normalizedVersion,
                    projectPath: nil,
                    packageKind: resolvedPackageKind
                )
                operations.append(operation)
                suggestedCommands.append(
                    suggestedCLICommand(for: operation, isCask: resolvedPackageKind == .cask)
                )
            }
        }

        let plan = ActionPlan(
            createdAt: now,
            source: source,
            operations: operations
        )
        try planStore.save(plan, now: now)

        let payload = PlanPayload(
            planID: plan.planID.uuidString.lowercased(),
            deepLink: plan.deepLinkString,
            createdAt: plan.createdAt,
            expiresAt: plan.expiresAt,
            source: plan.source,
            operations: plan.operations,
            suggestedCLICommands: suggestedCommands,
            guardrailRedirects: redirects
        )

        let (encoded, truncated) = try encodePlanWithinBudget(
            payload: payload,
            correlationID: correlationID,
            catalogReady: catalogReady
        )

        let summary =
            "plan action=\(action.rawValue) ops=\(operations.count) redirects=\(redirects.count) plan_id=\(payload.planID)"
        return (
            payload,
            EncodedEnvelopeResult(
                data: encoded,
                ok: true,
                catalogReady: catalogReady,
                degraded: !catalogReady,
                stale: !catalogReady,
                truncated: truncated,
                summary: summary,
                errorCode: nil
            )
        )
    }

    // MARK: - Private Helpers

    private static func resolveBrewPackageKind(
        for token: String,
        action: PlanActionKind,
        catalogStore: CatalogStore
    ) -> PackageKind? {
        let installedCask = (try? catalogStore.installedRecord(kind: .cask, token: token)) != nil
        let installedFormula = (try? catalogStore.installedRecord(kind: .formula, token: token)) != nil
        if action == .upgrade || action == .uninstall {
            if installedCask && !installedFormula {
                return .cask
            }
            if installedFormula && !installedCask {
                return .formula
            }
            if installedCask && installedFormula {
                return nil
            }
        }

        let catalogCask = installedCask || ((try? catalogStore.catalogRecord(kind: .cask, token: token)) != nil)
        let catalogFormula =
            installedFormula || ((try? catalogStore.catalogRecord(kind: .formula, token: token)) != nil)
        if catalogCask && !catalogFormula {
            return .cask
        }
        if catalogFormula && !catalogCask {
            return .formula
        }
        return nil
    }

    static func parseActionKind(_ raw: String) throws(CLIValidationFailure) -> PlanActionKind {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "install":
            return .install
        case "upgrade":
            return .upgrade
        case "uninstall":
            return .uninstall
        case "switch-sdk", "switch_sdk":
            return .switchSDK
        default:
            let sanitized = CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 40)
            throw CLIValidationFailure(
                code: "invalid_action",
                message: "Unsupported plan action '\(sanitized)'.",
                recovery: "Use one of: install, upgrade, uninstall, switch-sdk."
            )
        }
    }

    private static func suggestedCLICommand(for operation: PlanOperation, isCask: Bool) -> String {
        switch operation.engine {
        case .brew:
            let caskFlag = isCask ? " --cask" : ""
            switch operation.action {
            case .install:
                return "brew install\(caskFlag) \(operation.target)"
            case .upgrade:
                return "brew upgrade\(caskFlag) \(operation.target)"
            case .uninstall:
                return "brew uninstall\(caskFlag) \(operation.target)"
            case .switchSDK:
                return "brew info \(operation.target)"
            }
        case .vfox:
            let sdkSpec = operation.version.map { "\(operation.target)@\($0)" } ?? operation.target
            switch operation.action {
            case .install:
                return "vfox add \(operation.target) && vfox install \(sdkSpec)"
            case .upgrade:
                return "vfox update \(operation.target) && vfox install \(sdkSpec)"
            case .uninstall:
                return "vfox uninstall \(sdkSpec)"
            case .switchSDK:
                if let projectPath = operation.projectPath {
                    let quotedPath = ShellConfigStore.posixSingleQuoted(projectPath)
                    return "cd \(quotedPath) && vfox use -p \(sdkSpec)"
                }
                return "vfox use -g \(sdkSpec)"
            }
        }
    }

}

struct PlanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Create a pure-intent dry-run plan and return a cmdrack://review-plan deep link."
    )

    @Option(name: .long, help: "Action type (install|upgrade|uninstall|switch-sdk).")
    var action: String = "install"

    @Option(name: .long, parsing: .upToNextOption, help: "Target package or SDK names.")
    var target: [String] = []

    @Option(name: .long, help: "Optional target SDK version.")
    var version: String?

    @Option(name: .long, help: "Optional project directory path for switch-sdk.")
    var project: String?

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let correlationID = UUID()
        do {
            let context = try ReadOnlyRuntimeContext(processRole: .cli, correlationID: correlationID)
            defer { context.close() }

            let (payload, envelope) = try ReadOnlyOperations.createActionPlan(
                context: context,
                actionRaw: action,
                targets: target,
                version: version,
                projectPath: project,
                source: .cli
            )
            if json {
                var data = envelope.data
                data.append(0x0A)
                CLIOutputWriter.writeStandardOutput(data)
            } else {
                var lines = [
                    "Plan ID: \(payload.planID)",
                    "Review link: \(payload.deepLink)",
                    "Operations: \(payload.operations.count)",
                ]
                for redirect in payload.guardrailRedirects {
                    lines.append("Guardrail: \(redirect.guidance)")
                }
                for command in payload.suggestedCLICommands {
                    lines.append("CLI: \(command)")
                }
                CLIOutputWriter.writeStandardOutputLine(lines.joined(separator: "\n"))
            }
        } catch let error as RackError {
            throw CLIOutputWriter.emitRackError(error, json: json, correlationID: correlationID)
        } catch let validation as CLIValidationFailure {
            throw CLIOutputWriter.emitFailure(
                code: validation.code,
                message: validation.message,
                recovery: validation.recovery,
                exitCode: validation.exitCode,
                json: json,
                correlationID: correlationID
            )
        }
    }
}

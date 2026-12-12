import ArgumentParser
import Foundation
import RackCore

@main
struct CmdRackCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cmdrack",
        abstract: "CmdRack read-only CLI and MCP server for Homebrew and vfox.",
        version: RackCoreInfo.version,
        subcommands: [
            StatusCommand.self,
            SearchCommand.self,
            PlanCommand.self,
            SkillCommand.self,
            MCPServerCommand.self,
        ]
    )
}

// MARK: - Shared Read-Only Bootstrap & Output Helpers

struct CLIValidationFailure: Error, Sendable, Equatable {
    let code: String
    let message: String
    let recovery: String?
    let exitCode: CLIExitCode

    init(
        code: String,
        message: String,
        recovery: String? = nil,
        exitCode: CLIExitCode = .validationError
    ) {
        self.code = code
        self.message = message
        self.recovery = recovery
        self.exitCode = exitCode
    }
}

struct EmptyPayload: Codable, Sendable, Equatable {}

struct ReadOnlyRuntimeContext: Sendable {
    let paths: AppPaths
    let processRole: ProcessRole
    let correlationID: UUID
    let databaseManager: DatabaseManager
    let catalogStore: CatalogStore
    let stateStore: StateStore
    let planStore: PlanStore
    let commandRunner: StructuredPipeRunner
    let httpFetcher: EphemeralHTTPFetcher
    let probeService: EnvironmentProbeService
    let proxySyncService: ProxySyncService
    let shellConfigStore: ShellConfigStore
    let runtimeGuardrail: RuntimeGuardrail
    let vfoxService: VfoxService
    let aiClientAdapter: AIClientConfigAdapter
    let logger: DiagnosticsLogger

    static func resolveAppPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppPaths {
        if let rawTestRoot = environment["CMDRACK_TEST_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawTestRoot.isEmpty
        {
            return AppPaths.isolated(
                root: URL(fileURLWithPath: rawTestRoot, isDirectory: true),
                environment: environment
            )
        }
        return AppPaths.live(environment: environment)
    }

    init(
        processRole: ProcessRole,
        correlationID: UUID = UUID(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws(RackError) {
        let resolvedPaths = Self.resolveAppPaths(environment: environment)
        let dbManager = try DatabaseManager(paths: resolvedPaths, readonly: true)
        let catalog = CatalogStore(databaseManager: dbManager)
        let state = StateStore(databaseManager: dbManager)
        let plans = PlanStore(paths: resolvedPaths)
        let runner = StructuredPipeRunner(
            processRole: processRole,
            paths: resolvedPaths,
            correlationID: correlationID,
            allowInteractiveSudo: false,
            inheritedEnvironment: environment
        )
        let fetcher = EphemeralHTTPFetcher()
        let probe = EnvironmentProbeService(
            paths: resolvedPaths,
            commandRunner: runner,
            httpFetcher: fetcher
        )
        let proxySync = ProxySyncService(
            paths: resolvedPaths,
            commandRunner: runner,
            stateStore: state
        )
        let shellStore = ShellConfigStore(
            paths: resolvedPaths,
            commandRunner: runner,
            stateStore: state
        )
        let guardrail = RuntimeGuardrail(catalogStore: catalog)
        let vfox = VfoxService(
            paths: resolvedPaths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalog,
            stateStore: state,
            proxySyncService: proxySync
        )
        let aiAdapter = AIClientConfigAdapter(paths: resolvedPaths)
        let category = processRole == .mcp ? "mcp" : "cli"
        let diagnosticsLogger = DiagnosticsLogger(
            processRole: processRole,
            correlationID: correlationID,
            category: category,
            paths: resolvedPaths
        )

        self.paths = resolvedPaths
        self.processRole = processRole
        self.correlationID = correlationID
        self.databaseManager = dbManager
        self.catalogStore = catalog
        self.stateStore = state
        self.planStore = plans
        self.commandRunner = runner
        self.httpFetcher = fetcher
        self.probeService = probe
        self.proxySyncService = proxySync
        self.shellConfigStore = shellStore
        self.runtimeGuardrail = guardrail
        self.vfoxService = vfox
        self.aiClientAdapter = aiAdapter
        self.logger = diagnosticsLogger
    }

    func close() {
        try? databaseManager.closeAll()
    }
}

enum CLIOutputWriter {
    static func writeStandardOutput(_ data: Data) {
        FileHandle.standardOutput.write(data)
    }

    static func writeStandardOutputLine(_ text: String) {
        let data = Data((text + "\n").utf8)
        FileHandle.standardOutput.write(data)
    }

    static func writeStandardErrorLine(_ text: String) {
        let redacted = CredentialRedactor.redact(text)
        let data = Data((redacted + "\n").utf8)
        FileHandle.standardError.write(data)
    }

    static func sanitizeAndRedact(_ text: String, maxLength: Int = 200) -> String {
        let stripped = CredentialRedactor.sanitizeUntrustedText(text, maxLength: Int.max)
        let redacted = CredentialRedactor.redact(stripped)
        return CredentialRedactor.sanitizeUntrustedText(redacted, maxLength: maxLength)
    }

    static func encodeErrorEnvelope(
        code: String,
        message: String,
        recovery: String?,
        correlationID: UUID,
        catalogReady: Bool,
        degraded: Bool
    ) -> Data {
        let cleanMessage = sanitizeAndRedact(message, maxLength: 400)
        let cleanRecovery = recovery.map { sanitizeAndRedact($0, maxLength: 300) }
        let envelope = CLIResponseEnvelope<EmptyPayload>(
            ok: false,
            correlationID: correlationID,
            stale: !catalogReady,
            catalogReady: catalogReady,
            degraded: degraded,
            truncated: false,
            data: nil,
            error: CLIErrorPayload(
                code: code,
                message: cleanMessage,
                recovery: cleanRecovery
            )
        )
        let encoder = ActionPlan.makeJSONEncoder()
        if let encoded = try? encoder.encode(envelope),
            encoded.count <= ResponseBudgetEnforcer.maxResponseBytes
        {
            return encoded
        }
        return Data(#"{"ok":false,"error":{"code":"internal_error","message":"Encoding failed."}}"#.utf8)
    }

    static func emitFailure(
        code: String,
        message: String,
        recovery: String?,
        exitCode: CLIExitCode,
        json: Bool,
        correlationID: UUID,
        catalogReady: Bool = false,
        degraded: Bool = true
    ) -> ExitCode {
        if json {
            let payload = encodeErrorEnvelope(
                code: code,
                message: message,
                recovery: recovery,
                correlationID: correlationID,
                catalogReady: catalogReady,
                degraded: degraded
            )
            var line = payload
            line.append(0x0A)
            writeStandardOutput(line)
        } else {
            let cleanMessage = CredentialRedactor.redact(message)
            writeStandardErrorLine("error [\(code)]: \(cleanMessage)")
            if let recovery, !recovery.isEmpty {
                writeStandardErrorLine("hint: \(CredentialRedactor.redact(recovery))")
            }
        }
        return ExitCode(exitCode.rawValue)
    }

    static func emitRackError(
        _ error: RackError,
        json: Bool,
        correlationID: UUID,
        catalogReady: Bool = false,
        degraded: Bool = true
    ) -> ExitCode {
        let payload = CLIErrorPayload(error: error)
        return emitFailure(
            code: payload.code,
            message: payload.message,
            recovery: payload.recovery,
            exitCode: error.cliExitCode,
            json: json,
            correlationID: correlationID,
            catalogReady: catalogReady,
            degraded: degraded
        )
    }
}

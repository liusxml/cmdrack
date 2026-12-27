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
            InventoryCommand.self,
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

    private static let isolatedPathOverrideEnvKeys: Set<String> = [
        "HOMEBREW_PREFIX",
        "HOMEBREW_CELLAR",
        "HOMEBREW_REPOSITORY",
        "XDG_CONFIG_HOME",
        "HOMEBREW_XDG_CONFIG_HOME",
        "VFOX_HOME",
        "ZDOTDIR",
    ]

    static func sanitizedEnvironment(
        for environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (paths: AppPaths, environment: [String: String]) {
        if let rawTestRoot = environment["CMDRACK_TEST_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawTestRoot.isEmpty
        {
            let rootURL = URL(fileURLWithPath: rawTestRoot, isDirectory: true).standardizedFileURL
            var filtered = environment
            for key in isolatedPathOverrideEnvKeys {
                if let rawValue = filtered[key], !isPath(rawValue, insideRoot: rootURL) {
                    filtered.removeValue(forKey: key)
                }
            }
            if let caskOpts = filtered["HOMEBREW_CASK_OPTS"], !caskOpts.isEmpty {
                let probePaths = AppPaths.isolated(root: rootURL, environment: ["HOMEBREW_CASK_OPTS": caskOpts])
                if !isPath(probePaths.homebrewCaskAppDirURL.path, insideRoot: rootURL) {
                    filtered.removeValue(forKey: "HOMEBREW_CASK_OPTS")
                }
            }
            let paths = AppPaths.isolated(root: rootURL, environment: filtered)
            return (paths, filtered)
        }
        return (AppPaths.live(environment: environment), environment)
    }

    static func resolveAppPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppPaths {
        sanitizedEnvironment(for: environment).paths
    }

    private static func isPath(_ rawPath: String, insideRoot rootURL: URL) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = AppPaths.expandTilde(trimmed, homeDirectoryURL: rootURL)
        let candidateResolved = expanded.resolvingSymlinksInPath().standardizedFileURL.path
        let rootResolved = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let normalizedRoot = rootResolved.hasSuffix("/") ? String(rootResolved.dropLast()) : rootResolved
        guard !normalizedRoot.isEmpty else { return false }
        return candidateResolved == normalizedRoot || candidateResolved.hasPrefix(normalizedRoot + "/")
    }

    init(
        processRole: ProcessRole,
        correlationID: UUID = UUID(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws(RackError) {
        let (resolvedPaths, effectiveEnvironment) = Self.sanitizedEnvironment(for: environment)
        let dbManager = try DatabaseManager(paths: resolvedPaths, readonly: true)
        let catalog = CatalogStore(databaseManager: dbManager)
        let state = StateStore(databaseManager: dbManager)
        let plans = PlanStore(paths: resolvedPaths)
        let runner = StructuredPipeRunner(
            processRole: processRole,
            paths: resolvedPaths,
            correlationID: correlationID,
            allowInteractiveSudo: false,
            inheritedEnvironment: effectiveEnvironment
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
        let clean = sanitizeAndRedact(text, maxLength: Int.max)
        let data = Data((clean + "\n").utf8)
        FileHandle.standardError.write(data)
    }

    static func sanitizeAndRedact(_ text: String, maxLength: Int = 200) -> String {
        CredentialRedactor.sanitizeAndRedact(text, maxLength: maxLength)
    }

    static func truncateToUTF8ByteLimit(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard maxBytes > 0 else { return ("", !text.isEmpty) }
        if text.utf8.count <= maxBytes {
            return (text, false)
        }
        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        guard maxBytes > ellipsisBytes else {
            return ("", true)
        }
        let contentLimit = maxBytes - ellipsisBytes
        var result = ""
        var usedBytes = 0
        for character in text {
            let charBytes = character.utf8.count
            if usedBytes + charBytes > contentLimit {
                break
            }
            result.append(character)
            usedBytes += charBytes
        }
        if result.isEmpty {
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                let scalarBytes = scalar.utf8.count
                if usedBytes + scalarBytes > contentLimit {
                    break
                }
                scalars.append(scalar)
                usedBytes += scalarBytes
            }
            result = String(scalars)
        }
        return (result + ellipsis, true)
    }

    static func encodeErrorEnvelope(
        code: String,
        message: String,
        recovery: String?,
        correlationID: UUID,
        catalogReady: Bool,
        degraded: Bool
    ) -> Data {
        let maxBytes = ResponseBudgetEnforcer.maxResponseBytes
        let sanitizedCode = sanitizeAndRedact(code, maxLength: 64)
        let boundedCode = truncateToUTF8ByteLimit(sanitizedCode, maxBytes: 64).text
        let safeCode = boundedCode.isEmpty ? "internal_error" : boundedCode

        let cleanMessage = sanitizeAndRedact(message, maxLength: 400)
        let cleanRecovery = recovery.map { sanitizeAndRedact($0, maxLength: 300) }
        let encoder = ActionPlan.makeJSONEncoder()

        func encode(
            message: String,
            recovery: String?,
            truncated: Bool
        ) -> Data? {
            let envelope = CLIResponseEnvelope<EmptyPayload>(
                ok: false,
                correlationID: correlationID,
                stale: !catalogReady,
                catalogReady: catalogReady,
                degraded: degraded,
                truncated: truncated,
                data: nil,
                error: CLIErrorPayload(
                    code: safeCode,
                    message: message,
                    recovery: recovery
                )
            )
            guard let encoded = try? encoder.encode(envelope), encoded.count <= maxBytes else {
                return nil
            }
            return encoded
        }

        if let full = encode(message: cleanMessage, recovery: cleanRecovery, truncated: false) {
            return full
        }

        let compactMessage = truncateToUTF8ByteLimit(cleanMessage, maxBytes: 512).text
        let compactRecovery = cleanRecovery.map { truncateToUTF8ByteLimit($0, maxBytes: 256).text }
        if let compact = encode(message: compactMessage, recovery: compactRecovery, truncated: true) {
            return compact
        }

        if let minimal = encode(
            message: "Error message truncated to fit response budget.",
            recovery: nil,
            truncated: true
        ) {
            return minimal
        }

        let fallback = CLIResponseEnvelope<EmptyPayload>(
            ok: false,
            correlationID: correlationID,
            stale: !catalogReady,
            catalogReady: catalogReady,
            degraded: degraded,
            truncated: true,
            data: nil,
            error: CLIErrorPayload(
                code: "internal_error",
                message: "Error response exceeded maximum budget.",
                recovery: nil
            )
        )
        return (try? encoder.encode(fallback)) ?? Data()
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
            let cleanCode = sanitizeAndRedact(code, maxLength: 64)
            writeStandardErrorLine("error [\(cleanCode)]: \(message)")
            if let recovery, !recovery.isEmpty {
                writeStandardErrorLine("hint: \(recovery)")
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

import ArgumentParser
import Foundation
import MCP
import RackCore
import System

struct MCPServerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp-server",
        abstract: "Start the stdio Model Context Protocol server."
    )

    static let toolDefinitions: [Tool] = [
        Tool(
            name: "rack_inspect_env",
            description:
                "Inspect local Homebrew, vfox, doctor, vulns cache, proxy, Zsh order, and catalog freshness.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "include_vulns": [
                        "type": "boolean",
                        "description": "Include cached brew vulns summary (default true).",
                    ]
                ],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        Tool(
            name: "rack_search_and_classify",
            description:
                "Search local Homebrew and vfox catalogs and classify runtime ownership (vfox vs brew).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Package or runtime search query.",
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 20,
                        "description": "Max results (default 10, max 20).",
                    ],
                ],
                "required": ["query"],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        Tool(
            name: "rack_inventory",
            description:
                "List installed Homebrew packages, vfox SDKs, and quick-launch aliases with pagination.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "scope": [
                        "type": "string",
                        "enum": ["all", "brew", "vfox", "aliases"],
                        "description": "Inventory scope (default all).",
                    ],
                    "filter": [
                        "type": "string",
                        "description": "Optional substring filter.",
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 50,
                        "description": "Page size (default 30, max 50).",
                    ],
                    "offset": [
                        "type": "integer",
                        "minimum": 0,
                        "description": "Pagination offset (default 0).",
                    ],
                ],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        Tool(
            name: "rack_plan_action",
            description:
                "Create a pure-intent install/upgrade/uninstall/switch_sdk plan and return a GUI review deep link.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["install", "upgrade", "uninstall", "switch_sdk"],
                        "description": "Requested action.",
                    ],
                    "targets": [
                        "type": "array",
                        "items": ["type": "string"],
                        "minItems": 1,
                        "description": "Package or SDK target names.",
                    ],
                    "version": [
                        "type": "string",
                        "description": "Optional target SDK version.",
                    ],
                    "project_path": [
                        "type": "string",
                        "description": "Optional project directory for switch_sdk.",
                    ],
                ],
                "required": ["action", "targets"],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
    ]

    func run() async throws {
        // First executable step: physically isolate STDOUT_FILENO via F_DUPFD_CLOEXEC
        // and redirect fd 1 -> fd 2 so accidental library writes never corrupt JSON-RPC.
        let isolatedStdout: FileDescriptor
        do {
            isolatedStdout = try UnsafeDarwinBridge.isolateStandardOutput()
        } catch {
            CLIOutputWriter.writeStandardErrorLine(
                "cmdrack mcp-server: failed to isolate stdout (\(error.code)): \(error.localizedDescription)"
            )
            throw ExitCode(error.cliExitCode.rawValue)
        }
        defer {
            try? isolatedStdout.close()
        }

        let (paths, environment) = ReadOnlyRuntimeContext.sanitizedEnvironment(
            for: ProcessInfo.processInfo.environment
        )
        let startupLogger = DiagnosticsLogger(processRole: .mcp, category: "mcp", paths: paths)
        do {
            try startupLogger.rotateMCPAuditLogIfNeeded()
        } catch {
            startupLogger.warning("mcp audit rotation failed code=\(error.code)")
            CLIOutputWriter.writeStandardErrorLine(
                "[correlation_id=\(startupLogger.correlationID.uuidString.lowercased())] warning: mcp audit rotation failed (\(error.code)): \(error.localizedDescription)"
            )
        }

        let server = Server(
            name: "cmdrack",
            version: RackCoreInfo.version,
            capabilities: Server.Capabilities(
                tools: Server.Capabilities.Tools(listChanged: false)
            )
        )

        await Self.registerTools(on: server, paths: paths, environment: environment)

        let transport = StdioTransport(
            input: .standardInput,
            output: isolatedStdout
        )

        do {
            try await server.start(transport: transport)
            try await server.waitUntilFinished()
            await server.stop()
        } catch let error as RackError {
            CLIOutputWriter.writeStandardErrorLine(
                "cmdrack mcp-server: \(error.code): \(error.localizedDescription)"
            )
            await server.stop()
            throw ExitCode(error.cliExitCode.rawValue)
        } catch {
            CLIOutputWriter.writeStandardErrorLine(
                "cmdrack mcp-server: transport terminated with error: \(error.localizedDescription)"
            )
            await server.stop()
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
    }

    // MARK: - Tool Registration & Execution

    private static func registerTools(
        on server: Server,
        paths: AppPaths,
        environment: [String: String]
    ) async {
        let toolsByName = Dictionary(uniqueKeysWithValues: toolDefinitions.map { ($0.name, $0) })

        if let inspectTool = toolsByName["rack_inspect_env"] {
            await server.addTool(inspectTool) { arguments, _ in
                await executeAuditedTool(
                    name: "rack_inspect_env",
                    paths: paths,
                    environment: environment
                ) { context in
                    let includeVulns = try optionalBool(arguments, key: "include_vulns") ?? true
                    let (_, envelope) = try await ReadOnlyOperations.inspectEnvironment(
                        context: context,
                        includeVulns: includeVulns
                    )
                    return envelope
                }
            }
        }

        if let searchTool = toolsByName["rack_search_and_classify"] {
            await server.addTool(searchTool) { arguments, _ in
                await executeAuditedTool(
                    name: "rack_search_and_classify",
                    paths: paths,
                    environment: environment
                ) { context in
                    let query = try requiredString(arguments, key: "query")
                    let limit = try optionalInt(arguments, key: "limit") ?? 10
                    let (_, envelope) = try await ReadOnlyOperations.searchAndClassify(
                        context: context,
                        rawQuery: query,
                        limit: limit,
                        maxAllowedLimit: 20
                    )
                    return envelope
                }
            }
        }

        if let inventoryTool = toolsByName["rack_inventory"] {
            await server.addTool(inventoryTool) { arguments, _ in
                await executeAuditedTool(
                    name: "rack_inventory",
                    paths: paths,
                    environment: environment
                ) { context in
                    let scope = try optionalString(arguments, key: "scope")
                    let filter = try optionalString(arguments, key: "filter")
                    let limit = try optionalInt(arguments, key: "limit") ?? 30
                    let offset = try optionalInt(arguments, key: "offset") ?? 0
                    let (_, envelope) = try await ReadOnlyOperations.inventory(
                        context: context,
                        scopeRaw: scope,
                        filterRaw: filter,
                        limit: limit,
                        offset: offset
                    )
                    return envelope
                }
            }
        }

        if let planTool = toolsByName["rack_plan_action"] {
            await server.addTool(planTool) { arguments, _ in
                await executeAuditedTool(
                    name: "rack_plan_action",
                    paths: paths,
                    environment: environment
                ) { context in
                    let action = try requiredString(arguments, key: "action")
                    let targets = try requiredStringArray(arguments, key: "targets")
                    let version = try optionalString(arguments, key: "version")
                    let projectPath = try optionalString(arguments, key: "project_path")
                    let (_, envelope) = try ReadOnlyOperations.createActionPlan(
                        context: context,
                        actionRaw: action,
                        targets: targets,
                        version: version,
                        projectPath: projectPath,
                        source: .mcp
                    )
                    return envelope
                }
            }
        }
    }

    private static func executeAuditedTool(
        name: String,
        paths: AppPaths,
        environment: [String: String],
        operation: @Sendable (ReadOnlyRuntimeContext) async throws -> EncodedEnvelopeResult
    ) async -> CallTool.Result {
        let correlationID = UUID()
        let clock = ContinuousClock()
        let startedAt = clock.now
        let logger = DiagnosticsLogger(
            processRole: .mcp,
            correlationID: correlationID,
            category: "mcp",
            paths: paths
        )

        var ok = false
        var truncated = false
        var errorCode: String?
        var summary = "\(name) failed"
        var responseText: String

        do {
            let context = try ReadOnlyRuntimeContext(
                processRole: .mcp,
                correlationID: correlationID,
                environment: environment
            )
            defer { context.close() }

            let envelope = try await operation(context)
            ok = envelope.ok
            truncated = envelope.truncated
            errorCode = envelope.errorCode
            summary = envelope.summary
            responseText = envelope.utf8String
        } catch let rackError as RackError {
            let payload = CLIErrorPayload(error: rackError)
            errorCode = payload.code
            summary = "\(name) error=\(payload.code)"
            let errorData = CLIOutputWriter.encodeErrorEnvelope(
                code: payload.code,
                message: payload.message,
                recovery: payload.recovery,
                correlationID: correlationID,
                catalogReady: false,
                degraded: true
            )
            responseText = String(decoding: errorData, as: UTF8.self)
        } catch let validation as CLIValidationFailure {
            errorCode = validation.code
            summary = "\(name) error=\(validation.code)"
            let errorData = CLIOutputWriter.encodeErrorEnvelope(
                code: validation.code,
                message: validation.message,
                recovery: validation.recovery,
                correlationID: correlationID,
                catalogReady: false,
                degraded: true
            )
            responseText = String(decoding: errorData, as: UTF8.self)
        } catch {
            errorCode = "internal_error"
            summary = "\(name) error=internal_error"
            let errorData = CLIOutputWriter.encodeErrorEnvelope(
                code: "internal_error",
                message: error.localizedDescription,
                recovery: "Check CmdRack diagnostics and retry the tool call.",
                correlationID: correlationID,
                catalogReady: false,
                degraded: true
            )
            responseText = String(decoding: errorData, as: UTF8.self)
        }

        let durationMS = milliseconds(from: startedAt.duration(to: clock.now))
        logger.info("\(summary) ok=\(ok) duration_ms=\(durationMS)")
        do {
            try logger.appendMCPAuditEntry(
                MCPLogEntry(
                    correlationID: correlationID,
                    tool: name,
                    ok: ok,
                    durationMS: durationMS,
                    truncated: truncated,
                    summary: summary,
                    errorCode: errorCode
                )
            )
        } catch {
            logger.warning("mcp audit write failed code=\(error.code)")
            CLIOutputWriter.writeStandardErrorLine(
                "[correlation_id=\(correlationID.uuidString.lowercased())] warning: mcp audit write failed (\(error.code)): \(error.localizedDescription)"
            )
        }

        return CallTool.Result(
            content: [.text(responseText)],
            isError: !ok
        )
    }

    // MARK: - Strict MCP Argument Decoders

    private static func requiredString(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> String {
        guard let value = arguments[key] else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Missing required argument '\(key)'.",
                recovery: "Provide a string value for '\(key)'."
            )
        }
        guard let str = value.stringValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a string.",
                recovery: "Pass a JSON string for '\(key)'."
            )
        }
        return str
    }

    private static func optionalString(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> String? {
        guard let value = arguments[key], !value.isNull else {
            return nil
        }
        guard let str = value.stringValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a string.",
                recovery: "Pass a JSON string or omit '\(key)'."
            )
        }
        return str
    }

    private static func optionalBool(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> Bool? {
        guard let value = arguments[key], !value.isNull else {
            return nil
        }
        guard let flag = value.boolValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a boolean.",
                recovery: "Pass true, false, or omit '\(key)'."
            )
        }
        return flag
    }

    private static func optionalInt(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> Int? {
        guard let value = arguments[key], !value.isNull else {
            return nil
        }
        guard let number = value.intValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be an integer.",
                recovery: "Pass an integer or omit '\(key)'."
            )
        }
        return number
    }

    private static func requiredStringArray(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> [String] {
        guard let value = arguments[key] else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "Missing required argument '\(key)'.",
                recovery: "Provide a non-empty array of target package or SDK names."
            )
        }
        guard let rawArray = value.arrayValue else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "Argument '\(key)' must be an array of strings.",
                recovery: "Pass a JSON array of target names."
            )
        }
        var strings: [String] = []
        strings.reserveCapacity(rawArray.count)
        for element in rawArray {
            guard let text = element.stringValue else {
                throw CLIValidationFailure(
                    code: "invalid_target",
                    message: "Every item in '\(key)' must be a string.",
                    recovery: "Ensure all target names are JSON strings."
                )
            }
            strings.append(text)
        }
        return strings
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}

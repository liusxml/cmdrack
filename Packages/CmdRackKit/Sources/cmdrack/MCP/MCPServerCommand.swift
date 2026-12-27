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
                idempotentHint: true,
                openWorldHint: false
            )
        ),
        Tool(
            name: "rack_search_and_classify",
            description:
                "Search local Homebrew and vfox catalogs and classify runtime ownership (vfox vs brew).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Package or runtime search query."],
                    "limit": [
                        "type": "integer", "minimum": 1, "maximum": 20,
                        "description": "Max results (default 10, max 20).",
                    ],
                ],
                "required": ["query"],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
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
                        "type": "string", "enum": ["all", "brew", "vfox", "aliases", "services", "taps"],
                        "description": "Inventory scope (default all).",
                    ],
                    "filter": ["type": "string", "description": "Optional substring filter."],
                    "limit": [
                        "type": "integer", "minimum": 1, "maximum": 50,
                        "description": "Page size (default 30, max 50).",
                    ],
                    "offset": ["type": "integer", "minimum": 0, "description": "Pagination offset (default 0)."],
                ],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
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
                        "type": "string", "enum": ["install", "upgrade", "uninstall", "switch_sdk"],
                        "description": "Requested action.",
                    ],
                    "targets": [
                        "type": "array", "items": ["type": "string"], "minItems": 1,
                        "description": "Package or SDK target names.",
                    ],
                    "version": ["type": "string", "description": "Optional target SDK version."],
                    "project_path": [
                        "type": "string", "description": "Optional project directory for switch_sdk.",
                    ],
                ],
                "required": ["action", "targets"],
                "additionalProperties": false,
            ],
            annotations: Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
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
        defer { try? isolatedStdout.close() }

        let (paths, _) = ReadOnlyRuntimeContext.sanitizedEnvironment(
            for: ProcessInfo.processInfo.environment
        )
        let poolManager = ReadOnlyPoolManager(paths: paths)
        defer { poolManager.closeAll() }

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
            capabilities: Server.Capabilities(tools: Server.Capabilities.Tools(listChanged: false))
        )
        await Self.registerTools(
            on: server, paths: paths, poolManager: poolManager
        )

        let transport = StdioTransport(input: .standardInput, output: isolatedStdout)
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
        poolManager: ReadOnlyPoolManager
    ) async {
        let toolsByName = Dictionary(uniqueKeysWithValues: toolDefinitions.map { ($0.name, $0) })
        let snapshotService = SnapshotQueryService(paths: paths, poolManager: poolManager)

        if let inspectTool = toolsByName["rack_inspect_env"] {
            await server.addTool(inspectTool) { arguments, _ in
                await executeAuditedTool(name: "rack_inspect_env", paths: paths) { correlationID in
                    let includeVulns = try MCPArgumentDecoders.optionalBool(arguments, key: "include_vulns") ?? true
                    let (_, envelope) = try snapshotService.inspectEnvironment(
                        includeVulns: includeVulns, correlationID: correlationID
                    )
                    return envelope
                }
            }
        }

        if let searchTool = toolsByName["rack_search_and_classify"] {
            await server.addTool(searchTool) { arguments, _ in
                await executeAuditedTool(name: "rack_search_and_classify", paths: paths) { correlationID in
                    let query = try MCPArgumentDecoders.requiredString(arguments, key: "query")
                    let limit = try MCPArgumentDecoders.optionalInt(arguments, key: "limit") ?? 10
                    let (_, envelope) = try snapshotService.searchAndClassify(
                        rawQuery: query, limit: limit, maxAllowedLimit: 20, correlationID: correlationID
                    )
                    return envelope
                }
            }
        }

        if let inventoryTool = toolsByName["rack_inventory"] {
            await server.addTool(inventoryTool) { arguments, _ in
                await executeAuditedTool(name: "rack_inventory", paths: paths) { correlationID in
                    let scope = try MCPArgumentDecoders.optionalString(arguments, key: "scope")
                    let filter = try MCPArgumentDecoders.optionalString(arguments, key: "filter")
                    let limit = try MCPArgumentDecoders.optionalInt(arguments, key: "limit") ?? 30
                    let offset = try MCPArgumentDecoders.optionalInt(arguments, key: "offset") ?? 0
                    let (_, envelope) = try snapshotService.inventory(
                        scopeRaw: scope, filterRaw: filter, limit: limit, offset: offset, correlationID: correlationID
                    )
                    return envelope
                }
            }
        }

        if let planTool = toolsByName["rack_plan_action"] {
            await server.addTool(planTool) { arguments, _ in
                await executeAuditedTool(name: "rack_plan_action", paths: paths) { correlationID in
                    let action = try MCPArgumentDecoders.requiredString(arguments, key: "action")
                    let targets = try MCPArgumentDecoders.requiredStringArray(arguments, key: "targets")
                    let version = try MCPArgumentDecoders.optionalString(arguments, key: "version")
                    let projectPath = try MCPArgumentDecoders.optionalString(arguments, key: "project_path")
                    let result = try poolManager.withStores {
                        (catalogStore, _, catalogReady, _) throws(RackError) in
                        Result {
                            try ReadOnlyOperations.createActionPlan(
                                catalogStore: catalogStore,
                                planStore: PlanStore(paths: paths),
                                runtimeGuardrail: RuntimeGuardrail(catalogStore: catalogStore),
                                catalogReady: catalogReady,
                                correlationID: correlationID,
                                actionRaw: action,
                                targets: targets,
                                version: version,
                                projectPath: projectPath,
                                source: .mcp
                            )
                        }
                    }
                    let (_, envelope) = try result.get()
                    return envelope
                }
            }
        }
    }

    private static func executeAuditedTool(
        name: String,
        paths: AppPaths,
        operation: @Sendable (UUID) async throws -> EncodedEnvelopeResult
    ) async -> CallTool.Result {
        let correlationID = UUID()
        let clock = ContinuousClock()
        let startedAt = clock.now
        let logger = DiagnosticsLogger(
            processRole: .mcp, correlationID: correlationID, category: "mcp", paths: paths
        )

        var ok = false
        var truncated = false
        var errorCode: String?
        var summary = "\(name) failed"
        var responseText: String

        do {
            let envelope = try await operation(correlationID)
            ok = envelope.ok
            truncated = envelope.truncated
            errorCode = envelope.errorCode
            summary = envelope.summary
            responseText = envelope.utf8String
        } catch let rackError as RackError {
            let payload = CLIErrorPayload(error: rackError)
            errorCode = payload.code
            summary = "\(name) error=\(payload.code)"
            responseText = String(
                decoding: CLIOutputWriter.encodeErrorEnvelope(
                    code: payload.code, message: payload.message, recovery: payload.recovery,
                    correlationID: correlationID, catalogReady: false, degraded: true
                ),
                as: UTF8.self
            )
        } catch let validation as CLIValidationFailure {
            errorCode = validation.code
            summary = "\(name) error=\(validation.code)"
            responseText = String(
                decoding: CLIOutputWriter.encodeErrorEnvelope(
                    code: validation.code, message: validation.message, recovery: validation.recovery,
                    correlationID: correlationID, catalogReady: false, degraded: true
                ),
                as: UTF8.self
            )
        } catch {
            errorCode = "internal_error"
            summary = "\(name) error=internal_error"
            responseText = String(
                decoding: CLIOutputWriter.encodeErrorEnvelope(
                    code: "internal_error", message: error.localizedDescription,
                    recovery: "Check CmdRack diagnostics and retry the tool call.",
                    correlationID: correlationID, catalogReady: false, degraded: true
                ),
                as: UTF8.self
            )
        }

        let durationMS = milliseconds(from: startedAt.duration(to: clock.now))
        logger.info("\(summary) ok=\(ok) duration_ms=\(durationMS)")
        do {
            try logger.appendMCPAuditEntry(
                MCPLogEntry(
                    correlationID: correlationID, tool: name, ok: ok,
                    durationMS: durationMS, truncated: truncated, summary: summary, errorCode: errorCode
                )
            )
        } catch {
            logger.warning("mcp audit write failed code=\(error.code)")
            CLIOutputWriter.writeStandardErrorLine(
                "[correlation_id=\(correlationID.uuidString.lowercased())] warning: mcp audit write failed (\(error.code)): \(error.localizedDescription)"
            )
        }
        return CallTool.Result(content: [.text(responseText)], isError: !ok)
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
    }
}

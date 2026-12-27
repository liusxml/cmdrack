import Foundation
import Testing
import os

@testable import RackCore

private func makeVfoxTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func loadVfoxFixtureData(named filename: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures") else {
        throw RackError.ioError(path: "Fixtures/\(filename)", detail: "Test fixture missing.")
    }
    return try Data(contentsOf: url)
}

private func loadVfoxFixtureText(named filename: String) throws -> String {
    let data = try loadVfoxFixtureData(named: filename)
    return String(decoding: data, as: UTF8.self)
}

private final class VfoxStubCommandRunner: CommandRunning, Sendable {
    typealias Handler = @Sendable (CommandSpec) async throws(RackError) -> CommandOutput

    private let specsLock = OSAllocatedUnfairLock(initialState: [CommandSpec]())
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var recordedSpecs: [CommandSpec] {
        specsLock.withLock { $0 }
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        specsLock.withLock { $0.append(spec) }
        return try await handler(spec)
    }
}

private final class VfoxStubInteractiveRunner: InteractiveCommandRunning, Sendable {
    typealias Handler = @Sendable (InteractiveCommandSpec) async throws(RackError) -> InteractiveCommandResult

    private let specsLock = OSAllocatedUnfairLock(initialState: [InteractiveCommandSpec]())
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var recordedSpecs: [InteractiveCommandSpec] {
        specsLock.withLock { $0 }
    }

    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> InteractiveCommandResult {
        specsLock.withLock { $0.append(spec) }
        await onEvent?(.started(pid: 5150))
        let result = try await handler(spec)
        await onEvent?(.exited(exitCode: result.exitCode, durationMS: result.durationMS))
        return result
    }

    func cancelActiveProcess() async {}
}

private final class VfoxStubHTTPFetcher: HTTPFetching, Sendable {
    struct FetchCall: Sendable {
        let url: URL
        let etag: String?
        let timeoutTier: HTTPTimeoutTier
    }

    typealias Handler = @Sendable (FetchCall) async throws(RackError) -> HTTPResponse

    private let callsLock = OSAllocatedUnfairLock(initialState: [FetchCall]())
    private let handler: Handler

    init(handler: @escaping Handler = { _ in HTTPResponse(statusCode: 200) }) {
        self.handler = handler
    }

    var fetchCalls: [FetchCall] {
        callsLock.withLock { $0 }
    }

    func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        let call = FetchCall(url: url, etag: etag, timeoutTier: timeoutTier)
        callsLock.withLock { $0.append(call) }
        return try await handler(call)
    }

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        throw .networkError(detail: "unused")
    }
}

private func drainVfoxEvents(
    from stream: AsyncStream<RackDomainEvent>,
    finishing eventBus: RackEventBus
) async -> [RackDomainEvent] {
    await eventBus.finishAll()
    var collected: [RackDomainEvent] = []
    for await event in stream {
        collected.append(event)
    }
    return collected
}

private func createFakeInstalledPlugin(
    named name: String,
    under pluginsDir: URL,
    trustIn paths: AppPaths? = nil,
    stateStore: StateStore? = nil
) throws -> URL {
    let pluginDir = pluginsDir.appendingPathComponent(name, isDirectory: true)
    let hooksDir = pluginDir.appendingPathComponent("hooks", isDirectory: true)
    try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
    try Data("PLUGIN = { name = '\(name)', version = '0.5.6' }\n".utf8)
        .write(to: pluginDir.appendingPathComponent("metadata.lua"))
    try Data("function PLUGIN:Available(ctx) return {} end\n".utf8)
        .write(to: hooksDir.appendingPathComponent("available.lua"))
    if let paths {
        let store: any VfoxProvenanceStoring =
            stateStore?.vfoxProvenance
            ?? FileVfoxProvenanceStore(
                storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json", isDirectory: false)
            )
        let verifier = VfoxProvenanceVerifier(paths: paths, store: store)
        _ = try verifier.trustInstalledPlugin(
            plugin: name,
            sourceKind: .official,
            pluginDirectory: pluginDir
        )
    }
    return pluginDir
}

@Suite("VfoxService")
struct VfoxServiceTests {
    // MARK: - vfox config --list & set (Zero YAML)

    @Test("readConfig and setConfig use vfox config CLI and reject proxy keys")
    func configReadWriteAndProxyGuard() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-config")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let configListOutput = """
            plugin.http.timeout = 0s
            proxy.url = http://127.0.0.1:7890
            proxy.enable = true
            storage.sdkPath = ~/custom-sdks
            registry.address = https://registry.example.com/vfox-plugins/
            legacyVersionFile.enable = true
            legacyVersionFile.strategy = specified
            cache.availableHookDuration = 12h
            path.mode = baseline
            """

        let runner = VfoxStubCommandRunner { spec in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(exitCode: 0, stdout: Data(configListOutput.utf8), stderr: Data(), durationMS: 10)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore
        )

        let config = try await service.readConfig()
        #expect(config.registryAddress == "https://registry.example.com/vfox-plugins")
        #expect(config.sdkPath == "~/custom-sdks")
        #expect(config.pathMode == "baseline")
        #expect(config.legacyVersionFileEnabled)
        #expect(config.legacyVersionFileStrategy == "specified")
        #expect(config.cacheAvailableHookDuration == "12h")
        #expect(config.proxyEnabled)
        #expect(config.proxyURL == "http://127.0.0.1:7890")

        // Setting and unsetting non-proxy keys.
        try await service.setConfig(key: "path.mode", value: "legacy")
        try await service.setConfig(key: "storage.sdkPath", value: nil)
        #expect(runner.recordedSpecs.contains { $0.arguments == ["config", "path.mode", "legacy"] })
        #expect(runner.recordedSpecs.contains { $0.arguments == ["config", "--unset", "storage.sdkPath"] })

        // Proxy keys rejected so ProxySyncService remains sole proxy owner.
        await #expect(throws: RackError.forbiddenEnvVarOverwrite(name: "proxy.url")) {
            try await service.setConfig(key: "proxy.url", value: "http://127.0.0.1:8080")
        }
        await #expect(throws: RackError.forbiddenEnvVarOverwrite(name: "proxy.enable")) {
            try await service.setConfig(key: "proxy.enable", value: "true")
        }
        await #expect(throws: RackError.invalidEnvVarName(name: "--bad")) {
            try await service.setConfig(key: "--bad", value: "1")
        }
    }

    // MARK: - Plugin Catalog Sync (ETag/304 & vfox available CLI Fallback)

    @Test("syncPluginCatalog fetches index.json with ETag/304 and falls back to vfox available CLI")
    func pluginCatalogSyncAndFallback() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-reg")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_640_000)

        let indexJSON = Data(
            """
            [
              {"name":"nodejs","desc":"Node.js runtime","homepage":"https://github.com/version-fox/vfox-nodejs"},
              {"name":"python","description":"Python runtime","homepage":"https://github.com/version-fox/vfox-python","manifest_url":"https://custom/python.json"},
              {"name":"java","desc":"Java SDK","homepage":"https://github.com/version-fox/vfox-java","manifestUrl":"https://custom/java.json"}
            ]
            """.utf8
        )
        let availableCLIOutput = """
            \u{1B}[1mAVAILABLE PLUGINS\u{1B}[0m

              nodejs                   ✓  https://github.com/version-fox/vfox-nodejs
              python                   ✓  https://github.com/version-fox/vfox-python
              crystal                  ✗  https://github.com/yanecc/vfox-crystal

            Use 'vfox add <plugin>' to install
            """

        let httpModeLock = OSAllocatedUnfairLock(initialState: "ok")
        let cliFailLock = OSAllocatedUnfairLock(initialState: false)

        let fetcher = VfoxStubHTTPFetcher { call throws(RackError) in
            let mode = httpModeLock.withLock { $0 }
            switch mode {
            case "ok":
                return HTTPResponse(statusCode: 200, etag: "\"vfox-idx-1\"", body: indexJSON)
            case "notModified":
                #expect(call.etag == "\"vfox-idx-1\"")
                return HTTPResponse(statusCode: 304, etag: "\"vfox-idx-1\"", body: Data())
            default:
                throw .networkError(detail: "HTTP 404 for \(call.url.absoluteString)")
            }
        }
        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("registry.address = \n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["available"] {
                if cliFailLock.withLock({ $0 }) {
                    throw .commandFailed(command: "vfox available", exitCode: 1, stderrSummary: "offline")
                }
                return CommandOutput(exitCode: 0, stdout: Data(availableCLIOutput.utf8), stderr: Data(), durationMS: 30)
            }
            throw .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "unexpected")
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // 1. Successful index.json sync.
        let sync1 = try await service.syncPluginCatalog()
        #expect(sync1.outcome == .updated)
        #expect(sync1.recordCount == 3)
        #expect(!sync1.usedCLIFallback)
        #expect(try service.listPlugins(query: "node").first?.name == "nodejs")
        #expect(
            try catalogStore.vfoxPlugin(named: "nodejs")?.manifestURL
                == "\(VfoxService.defaultRegistryAddress)/nodejs.json"
        )
        #expect(try catalogStore.vfoxPlugin(named: "python")?.manifestURL == "https://custom/python.json")
        #expect(try catalogStore.vfoxPlugin(named: "java")?.manifestURL == "https://custom/java.json")

        // 2. Conditional ETag -> 304 Not Modified.
        httpModeLock.withLock { $0 = "notModified" }
        let sync2 = try await service.syncPluginCatalog()
        #expect(sync2.outcome == .notModified)
        #expect(sync2.recordCount == 3)

        // 3. index.json unavailable -> graceful fallback to `vfox available` CLI.
        httpModeLock.withLock { $0 = "fail" }
        let sync3 = try await service.syncPluginCatalog()
        #expect(sync3.outcome == .fallbackCLI)
        #expect(sync3.usedCLIFallback)
        #expect(sync3.recordCount == 3)
        #expect(try catalogStore.syncState(for: .vfoxRegistry)?.schemaFallbackUsed == true)
        #expect(try service.listPlugins(query: "crystal").first?.homepage == "https://github.com/yanecc/vfox-crystal")
        #expect(try catalogStore.vfoxPlugin(named: "Use") == nil)
        #expect(
            try catalogStore.vfoxPlugin(named: "nodejs")?.manifestURL
                == "\(VfoxService.defaultRegistryAddress)/nodejs.json"
        )

        // 4. Both index.json and CLI fail -> records lastError and rethrows.
        cliFailLock.withLock { $0 = true }
        await #expect(throws: RackError.self) {
            _ = try await service.syncPluginCatalog()
        }
        #expect(try catalogStore.syncState(for: .vfoxRegistry)?.lastError != nil)

        let events = await drainVfoxEvents(from: stream, finishing: eventBus)
        #expect(
            events == [
                .catalogUpdated(source: .vfoxRegistry, recordCount: 3, timestamp: fixedNow),
                .catalogUpdated(source: .vfoxRegistry, recordCount: 3, timestamp: fixedNow),
            ]
        )
    }

    // MARK: - Uninstalled Lua Guard, Single-Flight (5 Callers -> 1 Subprocess), 12h Cache + SWR & Rate Limit

    @Test("availableVersions blocks uninstalled Lua, coalesces 5 concurrent callers, caches 12h, and maps 403")
    func luaGuardSingleFlightCacheSWRAndRateLimit() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-avail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customVfoxHome = tempDir.appendingPathComponent("custom-vfox-home", isDirectory: true)
        let paths = AppPaths.isolated(
            root: tempDir,
            environment: [
                "VFOX_HOME": customVfoxHome.path,
                "GITHUB_TOKEN": "ghp_exampletoken1234567890",
            ]
        )
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        // Manual proxy to verify HTTP_PROXY / HTTPS_PROXY injection into `vfox plugin run`.
        try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": "http://127.0.0.1:7890",
                "https_proxy": "http://127.0.0.1:7890",
            ],
            to: paths.authoritativeBrewEnvURL
        )
        try stateStore.setProxyMode(.manual)

        let nodeFixture = try loadVfoxFixtureData(named: "vfox_available_nodejs.json")
        let pythonFixture = try loadVfoxFixtureData(named: "vfox_available_python.json")
        let javaFixture = try loadVfoxFixtureData(named: "vfox_available_java.json")

        let clockLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_765_650_000))
        let hookBehaviorLock = OSAllocatedUnfairLock(initialState: "ok")
        let availableCallCount = OSAllocatedUnfairLock(initialState: 0)

        // Deterministic Single-Flight synchronization gate (#30): holds the first in-flight `nodejs`
        // subprocess open until all 4 secondary callers have actually joined the shared Task.
        actor SingleFlightGate {
            private let targetJoinedWaiters: Int
            private var active = true
            private var joinedCount = 0
            private var stubContinuation: CheckedContinuation<Void, Never>?

            init(targetJoinedWaiters: Int) {
                self.targetJoinedWaiters = targetJoinedWaiters
            }

            func recordJoin(joinedExisting: Bool) {
                guard active, joinedExisting else { return }
                joinedCount += 1
                if joinedCount >= targetJoinedWaiters {
                    active = false
                    stubContinuation?.resume()
                    stubContinuation = nil
                }
            }

            func waitForWaitersIfActive() async {
                guard active else { return }
                if joinedCount >= targetJoinedWaiters {
                    active = false
                    return
                }
                await withCheckedContinuation { continuation in
                    stubContinuation = continuation
                }
            }

            func joinedWaiterCount() -> Int {
                joinedCount
            }
        }

        let singleFlightGate = SingleFlightGate(targetJoinedWaiters: 4)

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments.count == 7 && spec.arguments[0] == "plugin" && spec.arguments[1] == "run" {
                // Verify Phase 0 locked option-first argument order and limits.
                #expect(spec.arguments[2] == "--json")
                #expect(spec.arguments[3] == "--timeout")
                #expect(spec.arguments[4] == "25s")
                #expect(spec.arguments[6] == "Available")
                #expect(spec.timeout == .seconds(25))
                #expect(spec.outputByteLimit == CommandSpec.defaultOutputByteLimit)
                #expect(spec.environmentAdditions["HTTP_PROXY"] == "http://127.0.0.1:7890")
                #expect(spec.environmentAdditions["HTTPS_PROXY"] == "http://127.0.0.1:7890")
                #expect(spec.environmentAdditions["GITHUB_TOKEN"] == "ghp_exampletoken1234567890")
                #expect(spec.environmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)

                availableCallCount.withLock { $0 += 1 }
                let pluginDirPath = spec.arguments[5]
                if pluginDirPath.hasSuffix("/nodejs") {
                    await singleFlightGate.waitForWaitersIfActive()
                }

                let behavior = hookBehaviorLock.withLock { $0 }
                if behavior == "rateLimit" {
                    throw .commandFailed(
                        command: "vfox plugin run",
                        exitCode: 1,
                        stderrSummary: "HTTP 403 Forbidden: API rate limit exceeded. Retry-After: 90"
                    )
                }
                if behavior == "offline" {
                    throw .networkError(detail: "Network unreachable")
                }

                if pluginDirPath.hasSuffix("/python") {
                    return CommandOutput(exitCode: 0, stdout: pythonFixture, stderr: Data(), durationMS: 50)
                }
                if pluginDirPath.hasSuffix("/java") {
                    return CommandOutput(exitCode: 0, stdout: javaFixture, stderr: Data(), durationMS: 50)
                }
                return CommandOutput(exitCode: 0, stdout: nodeFixture, stderr: Data(), durationMS: 50)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 10)
        }

        let proxyService = ProxySyncService(paths: paths, commandRunner: runner, stateStore: stateStore)
        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxyService,
            nowProvider: { clockLock.withLock { $0 } },
            onSingleFlightJoin: { _, joinedExisting in
                await singleFlightGate.recordJoin(joinedExisting: joinedExisting)
            }
        )

        // 1. Uninstalled plugin MUST throw vfoxPluginNotInstalled with ZERO subprocess calls!
        await #expect(throws: RackError.vfoxPluginNotInstalled(plugin: "nodejs")) {
            _ = try await service.availableVersions(for: "nodejs")
        }
        #expect(runner.recordedSpecs.isEmpty)

        // Install plugin directories (nodejs & python in $VFOX_HOME/plugin, java in legacy ~/.version-fox/plugin).
        _ = try createFakeInstalledPlugin(
            named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: stateStore
        )
        _ = try createFakeInstalledPlugin(
            named: "python", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: stateStore
        )
        _ = try createFakeInstalledPlugin(
            named: "java", under: paths.vfoxLegacyPluginsDirURL, trustIn: paths, stateStore: stateStore
        )

        // 2. Single-Flight concurrency test: 5 concurrent callers trigger ONLY 1 subprocess!
        let concurrentResults = try await withThrowingTaskGroup(of: VfoxAvailableVersionsResult.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await service.availableVersions(for: "nodejs")
                }
            }
            var collected: [VfoxAvailableVersionsResult] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }
        #expect(concurrentResults.count == 5)
        #expect(availableCallCount.withLock { $0 } == 1)
        #expect(await singleFlightGate.joinedWaiterCount() == 4)
        for item in concurrentResults {
            #expect(item.versions.count == 3)
            #expect(item.versions[0].version == "22.14.0")
            #expect(item.versions[0].addition?.first?.name == "npm")
        }

        // 3. Decode all 3 `addition` shapes (`python` = null, `java` = [] + null via legacy dir).
        let pythonResult = try await service.availableVersions(for: "python")
        #expect(pythonResult.versions.count == 3)
        #expect(pythonResult.versions[0].addition == nil)

        let javaResult = try await service.availableVersions(for: "java")
        #expect(javaResult.versions.count == 3)
        #expect(javaResult.versions[0].addition == [])
        #expect(javaResult.versions[2].addition == nil)

        // 4. Within 12h TTL -> served strictly from SQLite cache (0 new subprocesses).
        let callsBeforeCacheHit = availableCallCount.withLock { $0 }
        clockLock.withLock { $0 = $0.addingTimeInterval(6 * 3_600) }
        let cachedNode = try await service.availableVersions(for: "nodejs")
        #expect(cachedNode.fromCache)
        #expect(!cachedNode.isStale)
        #expect(availableCallCount.withLock { $0 } == callsBeforeCacheHit)

        // 5. After 12h TTL + offline failure -> SWR fallback returns stale cached versions + fallbackError!
        clockLock.withLock { $0 = $0.addingTimeInterval(7 * 3_600) }
        hookBehaviorLock.withLock { $0 = "offline" }
        let swrResult = try await service.availableVersions(for: "nodejs")
        #expect(swrResult.fromCache)
        #expect(swrResult.isStale)
        #expect(swrResult.versions.count == 3)
        #expect(swrResult.fallbackError != nil)

        // 6. Force refresh (or no cache) with HTTP 403 rate-limit -> throws RackError.rateLimited!
        hookBehaviorLock.withLock { $0 = "rateLimit" }
        await #expect(throws: RackError.rateLimited(source: "vfox:nodejs", retryAfter: 90)) {
            _ = try await service.availableVersions(for: "nodejs", forceRefresh: true)
        }

        // 7. Custom `--source` plugin disables background auto-refresh while allowing explicit refresh.
        let customSourceURL = try #require(URL(string: "https://example.com/custom-lua.zip"))
        try await service.addPlugin(name: "customlang", sourceURL: customSourceURL)
        #expect(await service.isCustomSourcePlugin("customlang"))
        _ = try createFakeInstalledPlugin(named: "customlang", under: paths.vfoxPluginsDirURL)

        let callsBeforeBgSkip = availableCallCount.withLock { $0 }
        let bgSkipped = try await service.availableVersions(for: "customlang", isBackgroundAutoRefresh: true)
        #expect(bgSkipped.skippedBackgroundAutoRefresh)
        #expect(availableCallCount.withLock { $0 } == callsBeforeBgSkip)
    }

    // MARK: - Local SDK Matrix, Plugin Info, Doctor (Exit 1), ANSI-Stripped `vfox ls`

    @Test("localSDKMatrix combines current, filesystem scan, ANSI vfox ls fallback, info, and doctor exit 1")
    func localSDKMatrixInfoAndDoctor() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-matrix")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_660_000)

        // Create installed plugin dirs and on-disk SDK version dirs under ~/.vfox/cache/nodejs/v-22.14.0.
        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths)
        _ = try createFakeInstalledPlugin(named: "rust", under: paths.vfoxPluginsDirURL, trustIn: paths)
        let nodeCacheVer = paths.vfoxConfigRootDirURL
            .appendingPathComponent("cache/nodejs/v-22.14.0", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeCacheVer, withIntermediateDirectories: true)

        let currentFixture = try loadVfoxFixtureData(named: "vfox_current.json")
        let doctorFixture = try loadVfoxFixtureData(named: "vfox_doctor_exit1.json")
        let lsAnsiText = try loadVfoxFixtureText(named: "vfox_ls_ansi.txt")
        let infoJSON = Data(
            """
            {
              "name": "nodejs",
              "version": "0.5.6",
              "homepage": "https://github.com/version-fox/vfox-nodejs",
              "installPath": "/opt/vfox/cache/nodejs",
              "description": "Node.js runtime environment."
            }
            """.utf8
        )

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["current", "--json"] {
                return CommandOutput(exitCode: 0, stdout: currentFixture, stderr: Data(), durationMS: 20)
            }
            if spec.arguments == ["info", "--json", "nodejs"] {
                return CommandOutput(exitCode: 0, stdout: infoJSON, stderr: Data(), durationMS: 10)
            }
            if spec.arguments == ["doctor", "--json"] {
                #expect(spec.acceptedExitCodes == [0, 1])
                return CommandOutput(exitCode: 1, stdout: doctorFixture, stderr: Data(), durationMS: 30)
            }
            if spec.arguments == ["ls"] {
                #expect(spec.acceptedExitCodes == [0, 1])
                return CommandOutput(exitCode: 0, stdout: Data(lsAnsiText.utf8), stderr: Data(), durationMS: 15)
            }
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("storage.sdkPath = \n".utf8), stderr: Data(), durationMS: 5)
            }
            throw .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "unexpected")
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // Direct ANSI-stripped `vfox ls` parser check.
        let parsedLS = VfoxService.parseVfoxListOutput(lsAnsiText)
        #expect(parsedLS["java"] == ["21.0.6+7-zulu", "17.0.14+7-zulu"])
        #expect(parsedLS["nodejs"] == ["22.14.0", "20.19.0"])
        #expect(parsedLS["python"] == ["3.13.2"])
        #expect(parsedLS["rust"] == [])

        // Local SDK matrix merges disk scan + current + ANSI `vfox ls` fallback.
        let matrix = try await service.localSDKMatrix()
        let nodeEntry = try #require(matrix.first { $0.plugin == "nodejs" })
        #expect(nodeEntry.activeVersion == "22.14.0")
        #expect(nodeEntry.activeScope == "global")
        #expect(nodeEntry.installedVersions.contains("22.14.0"))
        #expect(nodeEntry.installedVersions.contains("20.19.0"))

        let javaEntry = try #require(matrix.first { $0.plugin == "java" })
        #expect(javaEntry.installedVersions == ["21.0.6+7-zulu", "17.0.14+7-zulu"])

        let rustEntry = try #require(matrix.first { $0.plugin == "rust" })
        #expect(rustEntry.activeVersion == nil)
        #expect(rustEntry.installedVersions.isEmpty)

        // Plugin info.
        let info = try await service.pluginInfo(for: "nodejs")
        #expect(info.name == "nodejs")
        #expect(info.version == "0.5.6")

        // Doctor exit 1 persists DiagnosticSnapshot and publishes diagnosticsUpdated.
        let doctor = try await service.doctorReport()
        #expect(!doctor.ok)
        #expect(doctor.findings.count == 2)
        let snap = try #require(try catalogStore.diagnosticSnapshot(for: .vfoxDoctor))
        #expect(!snap.ok)

        let events = await drainVfoxEvents(from: stream, finishing: eventBus)
        #expect(events == [.diagnosticsUpdated(source: .vfoxDoctor, ok: false, timestamp: fixedNow)])
    }

    // MARK: - Write Flows: add -> install -> use -g, use -p + recent_projects, 0o700 Verification Script

    @Test("installVersion runs sequential add->install->use -g chain, aborts on step failure, and records use -p")
    func writeFlowsAndVerificationScript() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-writes")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_670_000)

        let failOnInstallLock = OSAllocatedUnfairLock(initialState: false)
        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments.first == "add", let added = spec.arguments.last {
                _ = try? createFakeInstalledPlugin(named: added, under: paths.vfoxPluginsDirURL)
                return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("storage.sdkPath = \n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments.first == "list" {
                return CommandOutput(
                    exitCode: 1, stdout: Data("no available version\n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["current", "--json"] {
                return CommandOutput(exitCode: 0, stdout: Data("{\"sdks\":[]}".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments.first == "install", failOnInstallLock.withLock({ $0 }) {
                throw .commandFailed(command: "vfox install", exitCode: 1, stderrSummary: "download failed")
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 15)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            stateStore: stateStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // 1. Full sequential chain for uninstalled plugin & first version: add -> install -> use -g.
        let chainResult = try await service.installVersion(plugin: "nodejs", version: "22.14.0")
        #expect(chainResult.didAddPlugin)
        #expect(chainResult.didSetGlobalDefault)
        #expect(chainResult.completedSteps == [.addPlugin, .installVersion, .setGlobalDefault])
        let recordedArgs = runner.recordedSpecs.map(\.arguments)
        let addIndex = try #require(recordedArgs.firstIndex(of: ["add", "nodejs"]))
        let installIndex = try #require(recordedArgs.firstIndex(of: ["install", "nodejs@22.14.0"]))
        let useIndex = try #require(recordedArgs.firstIndex(of: ["use", "-g", "nodejs@22.14.0"]))
        #expect(addIndex < installIndex && installIndex < useIndex)

        // 2. Abort-on-failure: when `install` fails, `use -g` MUST NOT be invoked!
        failOnInstallLock.withLock { $0 = true }
        await #expect(throws: RackError.self) {
            _ = try await service.installVersion(plugin: "python", version: "3.13.2")
        }
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["use", "-g", "python@3.13.2"] })
        failOnInstallLock.withLock { $0 = false }

        // 3. Interactive runner cancellation stops before `use -g`.
        let cancelRunner = VfoxStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 130, wasCancelled: true, durationMS: 20)
        }
        let cancelled = try await service.installVersion(
            plugin: "golang",
            version: "1.24.0",
            interactiveRunner: cancelRunner
        )
        #expect(cancelled.wasCancelled)
        #expect(!cancelled.didSetGlobalDefault)

        // 4. Global switch & project-scoped `use -p` recording `recent_projects`.
        try await service.useGlobalVersion(plugin: "nodejs", version: "22.14.0")
        #expect(runner.recordedSpecs.contains { $0.arguments == ["use", "-g", "nodejs@22.14.0"] })

        let projectDir = tempDir.appendingPathComponent("workspace/my-app", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try await service.useProjectVersion(plugin: "nodejs", version: "22.14.0", projectDirectory: projectDir)
        let projectSpec = try #require(runner.recordedSpecs.last { $0.arguments == ["use", "-p", "nodejs@22.14.0"] })
        #expect(projectSpec.workingDirectory == projectDir.standardizedFileURL.path)

        let recentProjects = try stateStore.listRecentProjects()
        #expect(recentProjects.first?.path == projectDir.standardizedFileURL.path)

        // Missing project dir throws ioError.
        await #expect(throws: RackError.self) {
            try await service.useProjectVersion(
                plugin: "nodejs",
                version: "22.14.0",
                projectDirectory: tempDir.appendingPathComponent("missing-dir", isDirectory: true)
            )
        }

        // 5. 0o700 verification script generator with POSIX single-quote escaping.
        let quotedProject = tempDir.appendingPathComponent("project's dir", isDirectory: true)
        try FileManager.default.createDirectory(at: quotedProject, withIntermediateDirectories: true)
        let scriptURL = try service.generateVerificationScript(
            for: "nodejs",
            expectedVersion: "22.14.0",
            projectDirectory: quotedProject
        )
        let status = UnsafeDarwinBridge.inspectPath(scriptURL.path)
        #expect(status.exists)
        #expect(!status.isSymlink)
        #expect(status.permissions == 0o700)

        let scriptBody = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(scriptBody.hasPrefix("#!/bin/zsh\n"))
        #expect(scriptBody.contains("node -v\n"))
        #expect(scriptBody.contains("rm -f -- "))
        #expect(scriptBody.contains("project'\\''s dir"))
        #expect(scriptBody.contains("cd -- "))
        #expect(scriptBody.contains("|| { echo 'Failed to enter project directory.' >&2; exit 1; }"))
        #expect(scriptBody.contains("exec \"${SHELL:-/bin/zsh}\" -l\n"))

        // Verification command mapping coverage.
        #expect(VfoxService.verificationCommand(for: "python") == "python3 --version")
        #expect(VfoxService.verificationCommand(for: "java") == "java -version")
        #expect(VfoxService.verificationCommand(for: "golang") == "go version")
        #expect(VfoxService.verificationCommand(for: "rust") == "rustc --version")
        #expect(VfoxService.verificationCommand(for: "bun") == "bun --version")
        #expect(VfoxService.verificationCommand(for: "maven") == "mvn -v")
        #expect(VfoxService.verificationCommand(for: "gradle") == "gradle --version")
        #expect(VfoxService.verificationCommand(for: "ruby") == "ruby -v")
        #expect(VfoxService.verificationCommand(for: "php") == "php -v")
        #expect(VfoxService.verificationCommand(for: "zig") == "zig version")
        #expect(VfoxService.verificationCommand(for: "elixir") == "elixir --version")
        #expect(VfoxService.verificationCommand(for: "dotnet") == "dotnet --version")
        #expect(VfoxService.verificationCommand(for: "unknown-sdk") == "vfox current")

        let allEvents = await drainVfoxEvents(from: stream, finishing: eventBus)
        let inventoryEvents = allEvents.filter { event in
            if case .vfoxInventoryChanged = event { return true }
            return false
        }
        // Step 1 (nodejs install), step 2 (python add before install error), step 3 (golang add before cancel),
        // step 4 (nodejs use -g + nodejs use -p) all emit vfoxInventoryChanged (#34).
        #expect(
            inventoryEvents == [
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "python", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "golang", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
            ]
        )
    }

    // MARK: - Edge Cases, Persistence, Disk Scans, Rate Limits & DTO Round-Trips

    @Test("VfoxService covers CLI fallbacks, custom source persistence, disk scans, error paths, and DTOs")
    func edgeCasesPersistenceAndDTORoundTrips() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-edges")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customVfoxHome = tempDir.appendingPathComponent("alt-vfox", isDirectory: true)
        let paths = AppPaths.isolated(root: tempDir, environment: ["VFOX_HOME": customVfoxHome.path])
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        try stateStore.setProxyMode(.disabled)

        // Create non-lua plugin dir + empty plugin dir for fingerprint coverage.
        let nonLuaPluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("nonlua", isDirectory: true)
        try FileManager.default.createDirectory(at: nonLuaPluginDir, withIntermediateDirectories: true)
        try Data("readme".utf8).write(to: nonLuaPluginDir.appendingPathComponent("README.txt"))

        let emptyPluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("emptyplug", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyPluginDir, withIntermediateDirectories: true)
        let edgeVerifier = VfoxProvenanceVerifier(paths: paths, store: stateStore.vfoxProvenance)
        _ = try edgeVerifier.trustInstalledPlugin(
            plugin: "nonlua",
            sourceKind: .official,
            pluginDirectory: nonLuaPluginDir
        )
        _ = try edgeVerifier.trustInstalledPlugin(
            plugin: "emptyplug",
            sourceKind: .official,
            pluginDirectory: emptyPluginDir
        )

        #expect(VfoxService.computePluginFingerprint(at: nonLuaPluginDir).hasPrefix("files-1-"))
        #expect(VfoxService.computePluginFingerprint(at: emptyPluginDir) == "empty")
        #expect(
            VfoxService.computePluginFingerprint(at: tempDir.appendingPathComponent("no-such-dir")) == "empty"
        )
        #expect(VfoxService.mapRateLimitIfApplicable(.brewNotInstalled, plugin: "nodejs") == .brewNotInstalled)
        #expect(
            VfoxService.mapRateLimitIfApplicable(
                .rateLimited(source: "upstream", retryAfter: 10),
                plugin: "nodejs"
            ) == .rateLimited(source: "upstream", retryAfter: 10)
        )
        #expect(
            VfoxService.mapRateLimitIfApplicable(
                .networkError(detail: "HTTP 429 Too Many Requests; retry in 45 seconds"),
                plugin: "nodejs"
            ) == .rateLimited(source: "vfox:nodejs", retryAfter: 45)
        )
        #expect(
            VfoxService.mapRateLimitIfApplicable(
                .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "unrelated error"),
                plugin: "nodejs"
            ) == .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "unrelated error")
        )

        // Create custom SDK path & default cache directories + symlink in sdks/ + excluded bin dir.
        let customSDKDir = tempDir.appendingPathComponent("custom-sdks", isDirectory: true)
        try FileManager.default.createDirectory(
            at: customSDKDir.appendingPathComponent("golang/1.24.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: customSDKDir.appendingPathComponent("golang/bin", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: paths.vfoxConfigRootDirURL.appendingPathComponent("cache/bun/v-1.2.4", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: paths.vfoxConfigRootDirURL.appendingPathComponent("sdks", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: paths.vfoxConfigRootDirURL.appendingPathComponent("sdks/bun"),
            withDestinationURL: paths.vfoxConfigRootDirURL.appendingPathComponent("cache/bun/v-1.2.4")
        )

        let modeLock = OSAllocatedUnfairLock(initialState: "nullAvailable")
        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            let mode = modeLock.withLock { $0 }
            if spec.arguments == ["config", "--list"] {
                throw .commandFailed(command: "vfox config --list", exitCode: 1, stderrSummary: "missing")
            }
            if spec.arguments == ["available"] {
                let text = """
                    AVAILABLE PLUGINS
                    -----------------
                      nodejs   ✓   https://github.com/version-fox/vfox-nodejs   Node runtime
                      --bad-token
                    """
                return CommandOutput(exitCode: 0, stdout: Data(text.utf8), stderr: Data(), durationMS: 10)
            }
            if spec.arguments.count >= 2 && spec.arguments[0] == "plugin" && spec.arguments[1] == "run" {
                if mode == "nullAvailable" {
                    return CommandOutput(exitCode: 0, stdout: Data("null\n".utf8), stderr: Data(), durationMS: 5)
                }
                return CommandOutput(exitCode: 0, stdout: Data("{invalid-json".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["doctor", "--json"] {
                if mode == "emptyDoctorExit1" {
                    return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data(), durationMS: 5)
                }
                return CommandOutput(
                    exitCode: 0, stdout: Data("{\"ok\":true,\"findings\":[]}".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["current", "--json"] {
                let json = Data(
                    """
                    {"sdks":[{"sdk":"golang","required":"1.24.0","scope":"global","installed":true,"active":"1.24.0"}]}
                    """.utf8
                )
                return CommandOutput(exitCode: 0, stdout: json, stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["ls"] {
                return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data("no sdk installed".utf8), durationMS: 5)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }

        let proxyService = ProxySyncService(paths: paths, commandRunner: runner, stateStore: stateStore)
        let fetcher = VfoxStubHTTPFetcher { _ throws(RackError) in
            HTTPResponse(statusCode: 200, body: Data("not-valid-json".utf8))
        }

        let service1 = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxyService
        )

        // 1. installedPluginDirectory rejects invalid plugin names.
        #expect(service1.installedPluginDirectory(for: "../evil") == nil)

        // 2. Non-configured registry overrides MUST NOT fall back to `vfox available` CLI (#25).
        await #expect(throws: RackError.self) {
            _ = try await service1.syncPluginCatalog(
                registryAddressOverride: "https://custom.example.com/plugins/",
                proxyConfig: ProxyConfig(mode: .disabled)
            )
        }
        await #expect(throws: RackError.self) {
            _ = try await service1.syncPluginCatalog(
                registryAddressOverride: "http://bad host with spaces"
            )
        }

        // Default sync (no override) falls back to `vfox available` CLI when index.json fails.
        let fallbackDefaultReg = try await service1.syncPluginCatalog()
        #expect(fallbackDefaultReg.usedCLIFallback)
        #expect(fallbackDefaultReg.recordCount == 1)
        #expect(fallbackDefaultReg.endpointURL == "\(VfoxService.defaultRegistryAddress)/index.json")
        #expect(try service1.listPlugins().first?.description == "Node runtime")
        #expect(
            try service1.listPlugins().first?.manifestURL == "\(VfoxService.defaultRegistryAddress)/nodejs.json"
        )

        // 3. availableVersions with `null` stdout -> [], invalid JSON -> jsonDecodeFailed.
        let nullRes = try await service1.availableVersions(for: "nonlua")
        #expect(nullRes.versions.isEmpty)

        modeLock.withLock { $0 = "badAvailable" }
        await #expect(throws: RackError.self) {
            _ = try await service1.availableVersions(for: "emptyplug", forceRefresh: true)
        }

        // 4. Custom source plugin persists to disk and reloads in a fresh VfoxService instance.
        let srcURL = try #require(URL(string: "https://example.com/myplug.zip"))
        try await service1.addPlugin(name: "myplug", sourceURL: srcURL, alias: "myalias")
        let service2 = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxyService
        )
        #expect(await service2.isCustomSourcePlugin("myalias"))

        // 5. doctorReport exit-1 empty stdout error and ok=true happy path.
        modeLock.withLock { $0 = "emptyDoctorExit1" }
        await #expect(throws: RackError.self) {
            _ = try await service1.doctorReport()
        }
        modeLock.withLock { $0 = "okDoctor" }
        let okDoc = try await service1.doctorReport()
        #expect(okDoc.ok)

        // 6. localSDKMatrix with explicit configuredSDKPath & dual cache roots (skipping symlink + bin).
        let matrix = try await service1.localSDKMatrix(configuredSDKPath: customSDKDir.path)
        let goEntry = try #require(matrix.first { $0.plugin == "golang" })
        #expect(goEntry.id == "golang")
        #expect(goEntry.installedVersions == ["1.24.0"])
        let bunEntry = try #require(matrix.first { $0.plugin == "bun" })
        #expect(bunEntry.installedVersions == ["1.2.4"])

        // 7. installVersion when plugin & version already exist -> skips add & use -g; interactive failure throws.
        _ = try createFakeInstalledPlugin(
            named: "bun", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: stateStore
        )
        let existingChain = try await service1.installVersion(plugin: "bun", version: "1.2.5")
        #expect(!existingChain.didAddPlugin)
        #expect(!existingChain.didSetGlobalDefault)
        #expect(existingChain.completedSteps == [.installVersion])

        let failInteractive = VfoxStubInteractiveRunner { spec in
            #expect(spec.environmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)
            return InteractiveCommandResult(exitCode: 2, wasCancelled: false, durationMS: 10)
        }
        await #expect(throws: RackError.self) {
            _ = try await service1.installVersion(plugin: "bun", version: "1.2.6", interactiveRunner: failInteractive)
        }

        // 8. generateVerificationScript without optional args + symlink destination guard.
        let minimalScript = try service1.generateVerificationScript(for: "python")
        let minimalBody = try String(contentsOf: minimalScript, encoding: .utf8)
        #expect(minimalBody.contains("Verifying python..."))
        #expect(minimalBody.contains("python3 --version"))

        let symlinkDest = tempDir.appendingPathComponent("symlink-verify-dir")
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: customSDKDir)
        #expect(throws: RackError.self) {
            _ = try service1.generateVerificationScript(for: "python", destinationDirectory: symlinkDest)
        }

        // 9. DTO initializers and Codable / Equatable round-trips.
        let encoder = ActionPlan.makeJSONEncoder()
        let decoder = ActionPlan.makeJSONDecoder()
        let now = Date(timeIntervalSince1970: 1_765_600_000)

        let cfg = VfoxConfigSnapshot(rawEntries: ["path.mode": "baseline"], pathMode: "baseline")
        #expect(try decoder.decode(VfoxConfigSnapshot.self, from: encoder.encode(cfg)) == cfg)

        let syncDTO = VfoxPluginCatalogSyncResult(
            endpointURL: "https://example.com/index.json",
            outcome: .updated,
            recordCount: 2,
            etag: "\"e\"",
            durationMS: 10
        )
        #expect(try decoder.decode(VfoxPluginCatalogSyncResult.self, from: encoder.encode(syncDTO)) == syncDTO)

        let curDTO = VfoxCurrentSDK(sdk: "nodejs", required: "22", scope: "global", installed: true, active: "22")
        #expect(try decoder.decode(VfoxCurrentSDK.self, from: encoder.encode(curDTO)) == curDTO)

        let infoDTO = VfoxPluginInfo(
            name: "nodejs", version: "0.5.6", homepage: "https://example.com", installPath: "/tmp", description: "Node")
        #expect(try decoder.decode(VfoxPluginInfo.self, from: encoder.encode(infoDTO)) == infoDTO)

        let docDTO = VfoxDoctorReport(
            ok: false,
            findings: [VfoxDoctorFinding(id: "f1", severity: "warning", message: "msg", detail: "det")],
            updatedAt: now
        )
        #expect(try decoder.decode(VfoxDoctorReport.self, from: encoder.encode(docDTO)) == docDTO)

        let localDTO = VfoxLocalSDKEntry(plugin: "nodejs", installedVersions: ["22.14.0"], activeVersion: "22.14.0")
        #expect(try decoder.decode(VfoxLocalSDKEntry.self, from: encoder.encode(localDTO)) == localDTO)
    }

    // MARK: - CodeRabbit Hardening Regressions (#16-#27, #31-#36)

    @Test(
        "Custom source provenance shares across live VfoxService instances, propagates persistence errors, and fails closed"
    )
    func customSourceProvenanceSharingAndFailClosed() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-provenance")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let hookCalls = OSAllocatedUnfairLock(initialState: 0)

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments.count >= 2 && spec.arguments[0] == "plugin" && spec.arguments[1] == "run" {
                hookCalls.withLock { $0 += 1 }
                return CommandOutput(exitCode: 0, stdout: Data("[]".utf8), stderr: Data(), durationMS: 5)
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }

        // Instantiate BOTH services before any mutation so cross-instance visibility without reload is tested (#16).
        let serviceA = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore
        )
        let serviceB = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore
        )

        let customSourceURL = try #require(URL(string: "https://example.com/thirdparty.zip"))
        try await serviceA.addPlugin(name: "thirdparty", sourceURL: customSourceURL)
        #expect(await serviceB.isCustomSourcePlugin("thirdparty"))

        // Corrupt the provenance file -> background auto-refresh MUST fail closed and skip Lua (#17).
        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths)
        let provenanceURL = paths.cachesDirURL.appendingPathComponent("vfox_custom_plugins.json")
        try Data("{not-json".utf8).write(to: provenanceURL)
        let bgCorruptResult = try await serviceB.availableVersions(for: "nodejs", isBackgroundAutoRefresh: true)
        #expect(bgCorruptResult.skippedBackgroundAutoRefresh)
        #expect(hookCalls.withLock { $0 } == 0)

        // Replace provenance file with symlink -> persistence error MUST propagate in both addPlugin and installVersion (#17).
        try FileManager.default.removeItem(at: provenanceURL)
        let targetFile = tempDir.appendingPathComponent("external.json")
        try Data("[]".utf8).write(to: targetFile)
        try FileManager.default.createSymbolicLink(at: provenanceURL, withDestinationURL: targetFile)

        await #expect(throws: RackError.self) {
            try await serviceA.addPlugin(name: "evilplug", sourceURL: customSourceURL)
        }
        await #expect(throws: RackError.self) {
            _ = try await serviceA.installVersion(plugin: "evilplug2", version: "1.0.0", sourceURL: customSourceURL)
        }
    }

    @Test("vfox doctor preserves healthy ok=true with warnings and decodes object-valued detail maps")
    func vfoxDoctorHealthyWarningsAndObjectDetail() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-doc-detail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_665_000)

        let doctorJSON = Data(
            """
            {
              "ok": true,
              "findings": [
                {
                  "id": "warn-object",
                  "severity": "warning",
                  "message": "Shell hook notice",
                  "detail": {
                    "path": "/opt/vfox",
                    "count": 2,
                    "ratio": 1.5,
                    "enabled": true,
                    "disabled": false,
                    "tags": ["a", "b"],
                    "nested": {"k": "v"},
                    "empty": null
                  }
                },
                {
                  "id": "warn-null",
                  "severity": "info",
                  "message": "Null detail",
                  "detail": null
                },
                {
                  "id": "warn-number",
                  "severity": "info",
                  "message": "Scalar detail",
                  "detail": 42
                }
              ]
            }
            """.utf8
        )
        let runner = VfoxStubCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: doctorJSON, stderr: Data(), durationMS: 12)
        }
        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // Exit 0 + ok=true with warnings stays ok==true while preserving findings (#18, #31).
        let report = try await service.doctorReport()
        #expect(report.ok)
        #expect(report.findings.count == 3)

        let objFinding = report.findings[0]
        #expect(objFinding.detailFields?["path"] == "/opt/vfox")
        #expect(objFinding.detailFields?["count"] == "2")
        #expect(objFinding.detailFields?["ratio"] == "1.5")
        #expect(objFinding.detailFields?["enabled"] == "true")
        #expect(objFinding.detailFields?["disabled"] == "false")
        #expect(objFinding.detailFields?["tags"] == "[a, b]")
        #expect(objFinding.detailFields?["nested"] == "{k: v}")
        #expect(objFinding.detailFields?["empty"] == "null")
        #expect(objFinding.detail?.contains("path=/opt/vfox") == true)

        #expect(report.findings[1].detail == nil)
        #expect(report.findings[2].detail == "42")

        // Round-trip cached DiagnosticSnapshot preserving detailFields.
        let cached = try #require(try catalogStore.diagnosticSnapshot(for: .vfoxDoctor))
        #expect(cached.ok)
        let decoded = try ActionPlan.makeJSONDecoder().decode(
            VfoxDoctorReport.self, from: Data(cached.payloadJSON.utf8))
        #expect(decoded.findings[0].detailFields == objFinding.detailFields)

        // Direct init with detailFields formats deterministic detail string.
        let directFinding = VfoxDoctorFinding(
            id: "f",
            severity: "warning",
            message: "m",
            detailFields: ["b": "2", "a": "1"]
        )
        #expect(directFinding.detail == "a=1, b=2")

        let events = await drainVfoxEvents(from: stream, finishing: eventBus)
        #expect(events == [.diagnosticsUpdated(source: .vfoxDoctor, ok: true, timestamp: fixedNow)])
    }

    @Test("installVersion tracks pending first-install global retry and emits partial inventory events")
    func pendingFirstInstallGlobalRetryAndPartialEvents() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-pending-global")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_675_000)

        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths)

        let failUseGlobalLock = OSAllocatedUnfairLock(initialState: true)
        let installedOnDiskLock = OSAllocatedUnfairLock(initialState: false)
        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("storage.sdkPath = \n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["list", "nodejs"] {
                if installedOnDiskLock.withLock({ $0 }) {
                    return CommandOutput(
                        exitCode: 0, stdout: Data("-> 22.14.0\n".utf8), stderr: Data(), durationMS: 5)
                }
                return CommandOutput(
                    exitCode: 1, stdout: Data("no available version\n".utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments.first == "install" {
                installedOnDiskLock.withLock { $0 = true }
                return CommandOutput(exitCode: 0, stdout: Data("installed\n".utf8), stderr: Data(), durationMS: 10)
            }
            if spec.arguments == ["use", "-g", "nodejs@22.14.0"], failUseGlobalLock.withLock({ $0 }) {
                throw .commandFailed(command: "vfox use -g", exitCode: 1, stderrSummary: "transient lock")
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // 1. First install where `use -g` fails persists pending marker and still emits .vfoxInventoryChanged (#19, #34).
        await #expect(throws: RackError.self) {
            _ = try await service.installVersion(plugin: "nodejs", version: "22.14.0")
        }
        #expect(service.pendingFirstInstallGlobalVersion(for: "nodejs") == "22.14.0")

        // 2. Installing a DIFFERENT version (20.19.0) must NOT auto-select global.
        let otherResult = try await service.installVersion(plugin: "nodejs", version: "20.19.0")
        #expect(!otherResult.didSetGlobalDefault)
        #expect(service.pendingFirstInstallGlobalVersion(for: "nodejs") == "22.14.0")

        // 3. Retrying the pending version (22.14.0) completes `use -g` and clears the marker!
        failUseGlobalLock.withLock { $0 = false }
        let retryResult = try await service.installVersion(plugin: "nodejs", version: "22.14.0")
        #expect(retryResult.didSetGlobalDefault)
        #expect(retryResult.completedSteps == [.installVersion, .setGlobalDefault])
        #expect(service.pendingFirstInstallGlobalVersion(for: "nodejs") == nil)

        let events = await drainVfoxEvents(from: stream, finishing: eventBus)
        let inventoryEvents = events.filter { event in
            if case .vfoxInventoryChanged = event { return true }
            return false
        }
        #expect(
            inventoryEvents == [
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
                .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow),
            ]
        )
    }

    @Test("useProjectVersion publishes vfoxInventoryChanged even when StateStore fails")
    func useProjectVersionPublishesEventBeforeStateStoreFailure() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-usep-fail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let rwDB = try DatabaseManager(paths: paths, readonly: false)
        let rwStateStore = StateStore(databaseManager: rwDB)
        _ = try createFakeInstalledPlugin(
            named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: rwStateStore
        )
        try rwDB.closeAll()
        let roDB = try DatabaseManager(paths: paths, readonly: true)
        defer { try? roDB.closeAll() }

        let catalogStore = CatalogStore(databaseManager: roDB)
        let readOnlyStateStore = StateStore(databaseManager: roDB)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_680_000)

        let runner = VfoxStubCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }
        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            stateStore: readOnlyStateStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        let projectDir = tempDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        await #expect(throws: RackError.self) {
            try await service.useProjectVersion(plugin: "nodejs", version: "22.14.0", projectDirectory: projectDir)
        }

        let events = await drainVfoxEvents(from: stream, finishing: eventBus)
        let inventoryEvents = events.filter { event in
            if case .vfoxInventoryChanged = event { return true }
            return false
        }
        #expect(inventoryEvents == [.vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow)])
    }

    @Test("generateVerificationScript preserves caller destination directory permissions and guards cd failure")
    func verificationScriptPreservesCallerDirModeAndGuardsCD() throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-verify-mode")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let sharedDir = tempDir.appendingPathComponent("shared-0755", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: sharedDir.path)

        let projectDir = tempDir.appendingPathComponent("my-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let service = VfoxService(
            paths: paths,
            commandRunner: VfoxStubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore
        )

        let scriptURL = try service.generateVerificationScript(
            for: "nodejs",
            expectedVersion: "22.14.0",
            projectDirectory: projectDir,
            destinationDirectory: sharedDir
        )

        // Caller-supplied directory mode MUST remain 0o755 while script file is 0o700 (#21).
        #expect(UnsafeDarwinBridge.inspectPath(sharedDir.path).permissions == 0o755)
        #expect(UnsafeDarwinBridge.inspectPath(scriptURL.path).permissions == 0o700)

        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(script.contains("cd -- "))
        #expect(script.contains("|| { echo 'Failed to enter project directory.' >&2; exit 1; }"))
    }

    @Test(
        "syncPluginCatalog serializes concurrent calls, clears omitted ETag, preserves healthy state on override failure, and addPlugin passes --alias"
    )
    func registrySyncSerializationOverrideIsolationAndAliasAdd() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-sync-serial")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let regAJSON = Data(
            #"[{"name":"nodejs","desc":"Node A","homepage":"https://example.com/a"}]"#.utf8
        )
        let regBJSON = Data(
            #"[{"name":"python","desc":"Python B","homepage":"https://example.com/b"}]"#.utf8
        )

        actor RegGate {
            private var regAEntered = false
            private var enterCont: CheckedContinuation<Void, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?
            private var released = false

            func enterRegA() async {
                regAEntered = true
                enterCont?.resume()
                enterCont = nil
                if !released {
                    await withCheckedContinuation { cont in
                        releaseCont = cont
                    }
                }
            }

            func waitForRegA() async {
                if regAEntered { return }
                await withCheckedContinuation { cont in
                    enterCont = cont
                }
            }

            func releaseRegA() {
                released = true
                releaseCont?.resume()
                releaseCont = nil
            }
        }

        let gate = RegGate()
        let fetcher = VfoxStubHTTPFetcher { call async throws(RackError) in
            if call.url.absoluteString == "https://reg-a.example/index.json" {
                await gate.enterRegA()
                return HTTPResponse(statusCode: 200, etag: "\"etag-a\"", body: regAJSON)
            }
            if call.url.absoluteString == "https://reg-b.example/index.json" {
                // Omit ETag on 200 to verify prior ETag is cleared (#26).
                return HTTPResponse(statusCode: 200, etag: nil, body: regBJSON)
            }
            throw .networkError(detail: "Registry C unreachable")
        }

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("registry.address = https://reg-a.example\n".utf8),
                    stderr: Data(),
                    durationMS: 5
                )
            }
            if spec.arguments == ["available"] {
                throw .commandFailed(
                    command: "vfox available", exitCode: 1, stderrSummary: "must not be called for override")
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalogStore
        )

        // 1. Concurrent syncPluginCatalog serializes cleanly (#32).
        let taskA = Task {
            try await service.syncPluginCatalog(registryAddressOverride: "https://reg-a.example")
        }
        await gate.waitForRegA()
        let taskB = Task {
            try await service.syncPluginCatalog(registryAddressOverride: "https://reg-b.example")
        }
        await Task.yield()
        await gate.releaseRegA()

        let resA = try await taskA.value
        let resB = try await taskB.value
        #expect(resA.recordCount == 1)
        #expect(resB.recordCount == 1)
        #expect(resB.etag == nil)
        #expect(
            fetcher.fetchCalls.map(\.url.absoluteString) == [
                "https://reg-a.example/index.json",
                "https://reg-b.example/index.json",
            ])

        // 200 without ETag clears stored ETag.
        let stateB = try #require(try catalogStore.syncState(for: .vfoxRegistry))
        #expect(stateB.endpointURL == "https://reg-b.example/index.json")
        #expect(stateB.etag == nil)

        // 2. Failing different override does NOT call CLI fallback, retains reg-b catalog & healthy sync_state (#25, #26).
        await #expect(throws: RackError.self) {
            _ = try await service.syncPluginCatalog(registryAddressOverride: "https://reg-c.example")
        }
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["available"] })
        #expect(try service.listPlugins().map(\.name) == ["python"])
        let stateAfterFail = try #require(try catalogStore.syncState(for: .vfoxRegistry))
        #expect(stateAfterFail.endpointURL == "https://reg-b.example/index.json")
        #expect(stateAfterFail.lastOKAt != nil)
        #expect(stateAfterFail.lastError != nil)

        // 3. Registry add with `--alias` without `--source` passes option-first `["add", "--alias", alias, name]` (#27).
        try await service.addPlugin(name: "nodejs", alias: "node-alt")
        #expect(runner.recordedSpecs.contains { $0.arguments == ["add", "--alias", "node-alt", "nodejs"] })
    }

    @Test("Rate limit matcher requires HTTP status context for 429 and ignores arbitrary filenames")
    func rateLimitHTTP429ContextMatching() {
        let nonRateLimitErrors: [RackError] = [
            .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "failed to extract sdk-4290.zip"),
            .networkError(detail: "checksum mismatch for artifact-429.tar.gz"),
            .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "listening on port 4291"),
        ]
        for err in nonRateLimitErrors {
            #expect(VfoxService.mapRateLimitIfApplicable(err, plugin: "nodejs") == err)
        }

        let rateLimitErrors: [RackError] = [
            .networkError(detail: "HTTP 429 from upstream"),
            .networkError(detail: "HTTP/2 429"),
            .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "status code: 429"),
            .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "429 Too Many Requests"),
        ]
        for err in rateLimitErrors {
            let mapped = VfoxService.mapRateLimitIfApplicable(err, plugin: "nodejs")
            if case .rateLimited(let source, _) = mapped {
                #expect(source == "vfox:nodejs")
            } else {
                Issue.record("Expected rateLimited for \(err)")
            }
        }
    }

    @Test(
        "localSDKMatrix derives activeScope accurately on project fallback and installVersion uses authoritative SDK root"
    )
    func projectFallbackScopeAndAuthoritativeFirstInstallDetection() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-scope-root")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let customSDKRoot = tempDir.appendingPathComponent("custom-sdk-root", isDirectory: true)
        let nodeCustomVer = customSDKRoot.appendingPathComponent("nodejs/v-22.14.0", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeCustomVer, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: paths.vfoxSDKsDirURL(configuredSDKPath: nil), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: paths.vfoxSDKsDirURL(configuredSDKPath: nil).appendingPathComponent("nodejs"),
            withDestinationURL: nodeCustomVer
        )
        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths)
        _ = try createFakeInstalledPlugin(named: "rust", under: paths.vfoxPluginsDirURL, trustIn: paths)

        let discoveryModeLock = OSAllocatedUnfairLock(initialState: "customRoot")
        let currentJSON = Data(
            """
            {
              "sdks": [
                {"sdk":"nodejs","required":"24.0.0","scope":"project","installed":false,"active":"22.14.0"},
                {"sdk":"python","required":"3.14.0","scope":"project","installed":false,"active":"3.13.2"},
                {"sdk":"java","required":"21.0.6","scope":"project","installed":true,"active":"21.0.6"}
              ]
            }
            """.utf8
        )

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            let mode = discoveryModeLock.withLock { $0 }
            if spec.arguments == ["current", "--json"] {
                return CommandOutput(exitCode: 0, stdout: currentJSON, stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["config", "--list"] {
                if mode == "failDiscovery" {
                    throw .commandFailed(command: "vfox config --list", exitCode: 1, stderrSummary: "unavailable")
                }
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("storage.sdkPath = \(customSDKRoot.path)\n".utf8),
                    stderr: Data(),
                    durationMS: 5
                )
            }
            if spec.arguments.first == "list" {
                if mode == "failDiscovery" {
                    throw .commandFailed(command: "vfox list", exitCode: 1, stderrSummary: "broken")
                }
                if spec.arguments == ["list", "rust"] {
                    return CommandOutput(exitCode: 0, stdout: Data("-> 1.85.0\n".utf8), stderr: Data(), durationMS: 5)
                }
                return CommandOutput(
                    exitCode: 1, stdout: Data("no available version\n".utf8), stderr: Data(), durationMS: 5)
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore
        )

        // 1. Project fallback scope resolution (#33).
        let matrix = try await service.localSDKMatrix()
        let nodeEntry = try #require(matrix.first { $0.plugin == "nodejs" })
        #expect(nodeEntry.activeScope == "global")
        let pythonEntry = try #require(matrix.first { $0.plugin == "python" })
        #expect(pythonEntry.activeScope == nil)
        let javaEntry = try #require(matrix.first { $0.plugin == "java" })
        #expect(javaEntry.activeScope == "project")

        // 2. Authoritative custom `storage.sdkPath` detects installed `nodejs` -> skips `use -g` (#36).
        let nodeInstall = try await service.installVersion(plugin: "nodejs", version: "24.0.0")
        #expect(!nodeInstall.didSetGlobalDefault)
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["use", "-g", "nodejs@24.0.0"] })

        // 3. `vfox list rust` returning an existing version -> skips `use -g` (#36).
        let rustInstall = try await service.installVersion(plugin: "rust", version: "1.86.0")
        #expect(!rustInstall.didSetGlobalDefault)

        // 4. When both `config --list` and `vfox list` fail -> conservatively skips `use -g` (#36).
        discoveryModeLock.withLock { $0 = "failDiscovery" }
        let unknownInstall = try await service.installVersion(plugin: "rust", version: "1.87.0")
        #expect(!unknownInstall.didSetGlobalDefault)
    }

    // MARK: - Phase 6 Symmetry: Uninstall, Unuse, Update/Remove Plugin, Project Sync, Reinstall & Doctor Adopt

    @Test(
        "uninstallVersion (no --yes), unuse -g/-p, update/remove plugin, install --all/--reinstall, and doctor --adopt")
    func phase6VfoxSymmetryOperations() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-phase6")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let eventStream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_720_000)

        let projectDir = tempDir.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        _ = try createFakeInstalledPlugin(
            named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: stateStore
        )
        _ = try createFakeInstalledPlugin(
            named: "my-custom", under: paths.vfoxPluginsDirURL, trustIn: paths, stateStore: stateStore
        )

        let doctorAdoptedJSON = """
            {"ok": true, "findings": []}
            """

        let runner = VfoxStubCommandRunner { spec in
            if spec.arguments == ["doctor", "--json"] {
                return CommandOutput(exitCode: 0, stdout: Data(doctorAdoptedJSON.utf8), stderr: Data(), durationMS: 8)
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 8)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            stateStore: stateStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // Seed custom source provenance & cached versions so removePlugin/updatePlugin invalidation is verified.
        try await service.addPlugin(
            name: "my-custom",
            sourceURL: URL(string: "https://example.com/my-custom.zip"),
            alias: "my-custom"
        )
        #expect(await service.isCustomSourcePlugin("my-custom"))
        try catalogStore.upsertVfoxVersionsCache(
            VfoxVersionsCacheRecord(
                cacheKey: "nodejs|fp|reg",
                pluginName: "nodejs",
                versions: [VfoxAvailableVersionDTO(version: "22.14.0")],
                fetchedAt: fixedNow
            )
        )

        // 1. uninstallVersion passes exact `vfox uninstall <plugin>@<version>` with ZERO `--yes`/`-y`.
        try await service.uninstallVersion(plugin: "nodejs", version: "20.18.0")
        let uninstallSpec = try #require(runner.recordedSpecs.first { $0.arguments.first == "uninstall" })
        #expect(uninstallSpec.arguments == ["uninstall", "nodejs@20.18.0"])
        #expect(!uninstallSpec.arguments.contains("--yes") && !uninstallSpec.arguments.contains("-y"))

        // Reject invalid identifiers.
        await #expect(throws: RackError.self) {
            try await service.uninstallVersion(plugin: "--evil", version: "20.0.0")
        }

        // 2. unuseGlobalVersion & unuseProjectVersion.
        try await service.unuseGlobalVersion(plugin: "nodejs")
        #expect(runner.recordedSpecs.contains { $0.arguments == ["unuse", "-g", "nodejs"] })

        try await service.unuseProjectVersion(plugin: "nodejs", projectDirectory: projectDir)
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["unuse", "-p", "nodejs"] && $0.workingDirectory == projectDir.standardizedFileURL.path
            }
        )

        let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        await #expect(throws: RackError.self) {
            try await service.unuseProjectVersion(plugin: "nodejs", projectDirectory: missingDir)
        }

        // 3. updatePlugin & updateAllPlugins update per plugin and invalidate cached remote versions.
        try await service.updatePlugin("nodejs")
        #expect(runner.recordedSpecs.contains { $0.arguments == ["update", "nodejs"] })
        #expect(try catalogStore.vfoxVersionsCache(forKey: "nodejs|fp|reg", requireFresh: false, at: fixedNow) == nil)

        try await service.updateAllPlugins()
        #expect(runner.recordedSpecs.contains { $0.arguments == ["update", "my-custom"] })
        #expect(runner.recordedSpecs.filter { $0.arguments == ["update", "nodejs"] }.count >= 2)

        // 4. removePlugin passes `--yes` and clears custom-source provenance.
        try await service.removePlugin("my-custom")
        try? FileManager.default.removeItem(
            at: paths.vfoxPluginsDirURL.appendingPathComponent("my-custom", isDirectory: true)
        )
        #expect(runner.recordedSpecs.contains { $0.arguments == ["remove", "--yes", "my-custom"] })
        #expect(await service.isCustomSourcePlugin("my-custom") == false)

        // 5. installProjectSDKs (`vfox install --all --yes`) both non-interactive & interactive + cancellation.
        let projectSync = try await service.installProjectSDKs(projectDirectory: projectDir)
        #expect(!projectSync.wasCancelled)
        #expect(projectSync.arguments == ["install", "--all", "--yes"])
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["install", "--all", "--yes"]
                    && $0.workingDirectory == projectDir.standardizedFileURL.path
            }
        )
        let recents = try stateStore.listRecentProjects()
        #expect(recents.contains { $0.path == projectDir.standardizedFileURL.path })

        await #expect(throws: RackError.self) {
            _ = try await service.installProjectSDKs(projectDirectory: missingDir)
        }

        let interactiveRunner = VfoxStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 20)
        }
        let interactiveSync = try await service.installProjectSDKs(
            projectDirectory: projectDir,
            interactiveRunner: interactiveRunner
        )
        #expect(!interactiveSync.wasCancelled)
        #expect(interactiveRunner.recordedSpecs.last?.arguments == ["install", "--all", "--yes"])

        // 6. reinstallVersion (`vfox install --reinstall --yes <plugin>@<version>`).
        let reinstallRes = try await service.reinstallVersion(plugin: "nodejs", version: "22.14.0")
        #expect(!reinstallRes.wasCancelled)
        #expect(
            runner.recordedSpecs.contains { $0.arguments == ["install", "--reinstall", "--yes", "nodejs@22.14.0"] })

        let cancellingInteractive = VfoxStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 130, wasCancelled: true, durationMS: 5)
        }
        let cancelledReinstall = try await service.reinstallVersion(
            plugin: "nodejs",
            version: "22.14.0",
            interactiveRunner: cancellingInteractive
        )
        #expect(cancelledReinstall.wasCancelled)

        // 7. adoptDoctorReceipts (`vfox doctor --adopt [target]`) and `hasAdoptableReceipts`.
        let findingWithReceipt = VfoxDoctorReport(
            ok: false,
            findings: [
                VfoxDoctorFinding(id: "missing_receipt", severity: "warning", message: "Run vfox doctor --adopt")
            ]
        )
        #expect(findingWithReceipt.hasAdoptableReceipts)
        let cleanDoctor = VfoxDoctorReport(ok: true, findings: [])
        #expect(!cleanDoctor.hasAdoptableReceipts)

        let adoptedReport = try await service.adoptDoctorReceipts()
        #expect(adoptedReport.ok)
        #expect(runner.recordedSpecs.contains { $0.arguments == ["doctor", "--adopt"] })

        _ = try await service.adoptDoctorReceipts(target: "nodejs@22.14.0")
        #expect(runner.recordedSpecs.contains { $0.arguments == ["doctor", "--adopt", "nodejs@22.14.0"] })

        let events = await drainVfoxEvents(from: eventStream, finishing: eventBus)
        let inventoryEvents = events.filter {
            if case .vfoxInventoryChanged = $0 { return true }
            return false
        }
        #expect(inventoryEvents.count >= 8)
    }

    @Test("updateAllPlugins aggregates partial errors, failed batch/adopt reconcile, and .vfox.toml parser works")
    func partialFailureReconciliationAndManifestParsing() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-partial-reconcile")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let eventStream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_721_000)

        let projectDir = tempDir.appendingPathComponent("manifest-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let toml = """
            # project toolchain
            [tools]
            nodejs = "22.14.0" # lts
            python = '3.13.2'

            [env]
            APP_ENV = "dev"
            """
        try Data(toml.utf8).write(to: projectDir.appendingPathComponent(".vfox.toml"))

        let manifest = VfoxService.readProjectManifest(in: projectDir)
        #expect(manifest.hasManifestFile)
        #expect(manifest.tools == ["nodejs": "22.14.0", "python": "3.13.2"])

        let emptyDir = tempDir.appendingPathComponent("no-manifest", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(!VfoxService.readProjectManifest(in: emptyDir).hasManifestFile)

        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL, trustIn: paths)
        _ = try createFakeInstalledPlugin(named: "broken", under: paths.vfoxPluginsDirURL, trustIn: paths)
        try catalogStore.upsertVfoxVersionsCache(
            VfoxVersionsCacheRecord(
                cacheKey: "nodejs|fp|reg",
                pluginName: "nodejs",
                versions: [VfoxAvailableVersionDTO(version: "22.14.0")],
                fetchedAt: fixedNow
            )
        )

        let runner = VfoxStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["update", "broken"] {
                throw .commandFailed(command: "vfox update broken", exitCode: 1, stderrSummary: "registry 500")
            }
            if spec.arguments == ["install", "--all", "--yes"]
                || spec.arguments == ["install", "--reinstall", "--yes", "nodejs@22.14.0"]
                || spec.arguments == ["doctor", "--adopt"]
            {
                throw .commandFailed(
                    command: "vfox \(spec.arguments.joined(separator: " "))",
                    exitCode: 1,
                    stderrSummary: "partial failure"
                )
            }
            if spec.arguments == ["doctor", "--json"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data(#"{"ok": true, "findings": []}"#.utf8),
                    stderr: Data(),
                    durationMS: 5
                )
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok\n".utf8), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // updateAllPlugins updates `nodejs` (clearing its cache) AND surfaces `broken` failure.
        await #expect(throws: RackError.self) {
            try await service.updateAllPlugins()
        }
        #expect(try catalogStore.vfoxVersionsCache(forKey: "nodejs|fp|reg", requireFresh: false, at: fixedNow) == nil)

        // Failed installProjectSDKs & reinstallVersion (both non-interactive and interactive) invalidate inventory.
        await #expect(throws: RackError.self) {
            _ = try await service.installProjectSDKs(projectDirectory: projectDir)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.reinstallVersion(plugin: "nodejs", version: "22.14.0")
        }
        let failingInteractive = VfoxStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 1, wasCancelled: false, durationMS: 5)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.reinstallVersion(
                plugin: "nodejs",
                version: "22.14.0",
                interactiveRunner: failingInteractive
            )
        }

        // Failed adoptDoctorReceipts still refreshes doctorReport() and invalidates inventory before rethrowing.
        await #expect(throws: RackError.self) {
            _ = try await service.adoptDoctorReceipts()
        }
        #expect(runner.recordedSpecs.contains { $0.arguments == ["doctor", "--json"] })

        let events = await drainVfoxEvents(from: eventStream, finishing: eventBus)
        let inventoryEvents = events.filter {
            if case .vfoxInventoryChanged = $0 { return true }
            return false
        }
        let doctorEvents = events.filter {
            if case .diagnosticsUpdated(source: .vfoxDoctor, _, _) = $0 { return true }
            return false
        }
        #expect(inventoryEvents.count >= 5)
        #expect(doctorEvents.count == 1)
    }

    @Test("Provenance fail-closed blocks ls, list, install, use, unuse, uninstall, install --all, and reinstall")
    func provenanceFailClosedAcrossMutationsAndInventoryFallbacks() async throws {
        let tempDir = try makeVfoxTempDir(prefix: "vfox-p03-gate")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        let projectDir = tempDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        _ = try createFakeInstalledPlugin(named: "untrusted", under: paths.vfoxPluginsDirURL)

        let runner = VfoxStubCommandRunner { spec in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("storage.sdkPath = \n".utf8), stderr: Data(), durationMS: 5
                )
            }
            Issue.record("Unexpected plugin-loading subprocess: \(spec.arguments)")
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 0)
        }
        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: VfoxStubHTTPFetcher(),
            catalogStore: catalogStore,
            stateStore: stateStore
        )

        // localSDKMatrix skips both `current --json` and `vfox ls` when any plugin is untrusted.
        _ = try await service.localSDKMatrix()
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["ls"] })
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["current", "--json"] })

        // hasConfirmedZeroInstalledVersions skips `vfox list <plugin>` and returns false conservatively.
        let confirmedZero = await service.hasConfirmedZeroInstalledVersions(for: "untrusted")
        #expect(confirmedZero == false)
        #expect(!runner.recordedSpecs.contains { $0.arguments.first == "list" })

        // All per-plugin and batch plugin-loading mutations fail closed with ZERO plugin-loading subprocesses.
        await #expect(throws: RackError.self) {
            _ = try await service.installVersion(plugin: "untrusted", version: "1.0.0")
        }
        await #expect(throws: RackError.self) {
            try await service.useGlobalVersion(plugin: "untrusted", version: "1.0.0")
        }
        await #expect(throws: RackError.self) {
            try await service.useProjectVersion(plugin: "untrusted", version: "1.0.0", projectDirectory: projectDir)
        }
        await #expect(throws: RackError.self) {
            try await service.uninstallVersion(plugin: "untrusted", version: "1.0.0")
        }
        await #expect(throws: RackError.self) {
            try await service.unuseGlobalVersion(plugin: "untrusted")
        }
        await #expect(throws: RackError.self) {
            try await service.unuseProjectVersion(plugin: "untrusted", projectDirectory: projectDir)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.installProjectSDKs(projectDirectory: projectDir)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.reinstallVersion(plugin: "untrusted", version: "1.0.0")
        }
        #expect(runner.recordedSpecs.allSatisfy { $0.arguments == ["config", "--list"] })
    }
}

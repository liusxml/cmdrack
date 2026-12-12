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

    typealias Handler = @Sendable (FetchCall) throws(RackError) -> HTTPResponse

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
        return try handler(call)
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

private func createFakeInstalledPlugin(named name: String, under pluginsDir: URL) throws -> URL {
    let pluginDir = pluginsDir.appendingPathComponent(name, isDirectory: true)
    let hooksDir = pluginDir.appendingPathComponent("hooks", isDirectory: true)
    try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
    try Data("PLUGIN = { name = '\(name)', version = '0.5.6' }\n".utf8)
        .write(to: pluginDir.appendingPathComponent("metadata.lua"))
    try Data("function PLUGIN:Available(ctx) return {} end\n".utf8)
        .write(to: hooksDir.appendingPathComponent("available.lua"))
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

        // 4. Both index.json and CLI fail -> records lastError and rethrows.
        cliFailLock.withLock { $0 = true }
        await #expect(throws: RackError.self) {
            _ = try await service.syncPluginCatalog()
        }
        #expect(try catalogStore.syncState(for: .vfoxRegistry)?.lastError != nil)

        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .catalogUpdated(source: .vfoxRegistry, recordCount: 3, timestamp: fixedNow))
        #expect(await iterator.next() == .catalogUpdated(source: .vfoxRegistry, recordCount: 3, timestamp: fixedNow))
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
                // Brief sleep so all 5 concurrent callers overlap in flight.
                try? await Task.sleep(for: .milliseconds(80))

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

                let pluginDirPath = spec.arguments[5]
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
            nowProvider: { clockLock.withLock { $0 } }
        )

        // 1. Uninstalled plugin MUST throw vfoxPluginNotInstalled with ZERO subprocess calls!
        await #expect(throws: RackError.vfoxPluginNotInstalled(plugin: "nodejs")) {
            _ = try await service.availableVersions(for: "nodejs")
        }
        #expect(runner.recordedSpecs.isEmpty)

        // Install plugin directories (nodejs & python in $VFOX_HOME/plugin, java in legacy ~/.version-fox/plugin).
        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL)
        _ = try createFakeInstalledPlugin(named: "python", under: paths.vfoxPluginsDirURL)
        _ = try createFakeInstalledPlugin(named: "java", under: paths.vfoxLegacyPluginsDirURL)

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
        _ = try createFakeInstalledPlugin(named: "nodejs", under: paths.vfoxPluginsDirURL)
        _ = try createFakeInstalledPlugin(named: "rust", under: paths.vfoxPluginsDirURL)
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

        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .diagnosticsUpdated(source: .vfoxDoctor, ok: false, timestamp: fixedNow))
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

        await eventBus.finishAll()
        var inventoryEvents: [RackDomainEvent] = []
        for await event in stream {
            if case .vfoxInventoryChanged = event {
                inventoryEvents.append(event)
            }
        }
        #expect(inventoryEvents.count == 3)
        #expect(inventoryEvents.allSatisfy { $0 == .vfoxInventoryChanged(plugin: "nodejs", timestamp: fixedNow) })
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

        // 2. syncPluginCatalog with override, explicit proxy, invalid index.json -> CLI fallback, and invalid URL -> CLI fallback.
        let fallbackFromBadJSON = try await service1.syncPluginCatalog(
            registryAddressOverride: "https://custom.example.com/plugins/",
            proxyConfig: ProxyConfig(mode: .disabled)
        )
        #expect(fallbackFromBadJSON.usedCLIFallback)
        #expect(fallbackFromBadJSON.recordCount == 1)
        #expect(try service1.listPlugins().first?.description == "Node runtime")

        let fallbackFromBadURL = try await service1.syncPluginCatalog(
            registryAddressOverride: "http://bad host with spaces"
        )
        #expect(fallbackFromBadURL.usedCLIFallback)

        // Also test default fallback when readConfig() fails.
        let fallbackDefaultReg = try await service1.syncPluginCatalog()
        #expect(fallbackDefaultReg.endpointURL == "\(VfoxService.defaultRegistryAddress)/index.json")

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
        _ = try createFakeInstalledPlugin(named: "bun", under: paths.vfoxPluginsDirURL)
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
}

import Foundation
import Testing
import os

@testable import RackCore

private func makeBrewTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func loadBrewFixtureData(named filename: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures") else {
        throw RackError.ioError(path: "Fixtures/\(filename)", detail: "Test fixture missing.")
    }
    return try Data(contentsOf: url)
}

private final class BrewStubCommandRunner: CommandRunning, Sendable {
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

private final class BrewStubInteractiveRunner: InteractiveCommandRunning, Sendable {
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
        await onEvent?(.started(pid: 4242))
        if spec.requiresElevationHint {
            await onEvent?(.elevationPromptDetected)
        }
        let result = try await handler(spec)
        await onEvent?(.exited(exitCode: result.exitCode, durationMS: result.durationMS))
        return result
    }

    func cancelActiveProcess() async {}
}

private final class BrewStubHTTPFetcher: HTTPFetching, Sendable {
    struct DownloadCall: Sendable {
        let url: URL
        let headers: [String: String]
        let timeoutTier: HTTPTimeoutTier
        let proxyConfig: ProxyConfig?
    }

    typealias DownloadHandler = @Sendable (DownloadCall, URL) throws(RackError) -> HTTPDownloadResult

    private let callsLock = OSAllocatedUnfairLock(initialState: [DownloadCall]())
    private let downloadHandler: DownloadHandler

    init(downloadHandler: @escaping DownloadHandler) {
        self.downloadHandler = downloadHandler
    }

    var downloadCalls: [DownloadCall] {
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
        HTTPResponse(statusCode: 200)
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
        let call = DownloadCall(url: url, headers: headers, timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        callsLock.withLock { $0.append(call) }
        return try downloadHandler(call, destinationURL)
    }
}

private func writeDownloadPayload(_ data: Data, to destinationURL: URL) throws(RackError) {
    do {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destinationURL, options: .atomic)
    } catch {
        throw .ioError(path: destinationURL.path, detail: error.localizedDescription)
    }
}

@Suite("BrewService")
struct BrewServiceTests {
    // MARK: - Serial Streaming Catalog Sync, Runtime Owner, HasPkg & Local FTS5 Search

    @Test("syncCatalog streams cask.json then formula.json serially and supports non-blocking FTS5 search")
    func serialCatalogSyncAndLocalSearch() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-sync")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let eventStream = await eventBus.subscribe()

        let caskFixture = try loadBrewFixtureData(named: "cask.json")
        let formulaFixture = try loadBrewFixtureData(named: "formula.json")
        let fixedNow = Date(timeIntervalSince1970: 1_765_600_000)

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            throw .commandFailed(command: spec.executablePath, exitCode: 1, stderrSummary: "must not be called")
        }

        let fetcher = BrewStubHTTPFetcher { call, destination throws(RackError) in
            #expect(call.timeoutTier == .apiMetadata)
            if call.url.lastPathComponent == "cask.json" {
                try writeDownloadPayload(caskFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: "\"cask-v1\"",
                    bytesWritten: Int64(caskFixture.count)
                )
            } else if call.url.lastPathComponent == "formula.json" {
                try writeDownloadPayload(formulaFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: "\"formula-v1\"",
                    bytesWritten: Int64(formulaFixture.count)
                )
            }
            throw .networkError(detail: "Unexpected URL \(call.url)")
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        let report = try await service.syncCatalog()
        #expect(report.apiDomain == BrewService.defaultAPIDomain)
        #expect(report.cask.outcome == .updated)
        #expect(report.cask.recordCount == 6)
        #expect(report.cask.etag == "\"cask-v1\"")
        #expect(report.formula.outcome == .updated)
        #expect(report.formula.recordCount == 10)
        #expect(report.formula.etag == "\"formula-v1\"")

        // Verify strict serial ordering: cask.json FIRST, then formula.json.
        let calls = fetcher.downloadCalls
        #expect(calls.count == 2)
        #expect(calls[0].url.absoluteString == "https://formulae.brew.sh/api/cask.json")
        #expect(calls[1].url.absoluteString == "https://formulae.brew.sh/api/formula.json")

        // Verify runtimeOwner and hasPkgArtifact projection.
        let nodeRecord = try #require(try catalogStore.catalogRecord(kind: .formula, token: "node@22"))
        #expect(nodeRecord.runtimeOwner == "vfox")
        let exporterRecord = try #require(try catalogStore.catalogRecord(kind: .formula, token: "node_exporter"))
        #expect(exporterRecord.runtimeOwner == nil)
        let zoomRecord = try #require(try catalogStore.catalogRecord(kind: .cask, token: "zoom"))
        #expect(zoomRecord.hasPkgArtifact)
        let vpnRecord = try #require(try catalogStore.catalogRecord(kind: .cask, token: "corp-vpn-agent"))
        #expect(vpnRecord.hasPkgArtifact)
        let cotRecord = try #require(try catalogStore.catalogRecord(kind: .cask, token: "coteditor"))
        #expect(!cotRecord.hasPkgArtifact)

        // Verify sync_state & RackDomainEvent.catalogUpdated.
        let caskSyncState = try #require(try catalogStore.syncState(for: .brewCask))
        #expect(caskSyncState.etag == "\"cask-v1\"")
        #expect(caskSyncState.recordCount == 6)
        let formulaSyncState = try #require(try catalogStore.syncState(for: .brewFormula))
        #expect(formulaSyncState.etag == "\"formula-v1\"")
        #expect(formulaSyncState.recordCount == 10)

        var iterator = eventStream.makeAsyncIterator()
        let ev1 = await iterator.next()
        let ev2 = await iterator.next()
        #expect(ev1 == .catalogUpdated(source: .brewCask, recordCount: 6, timestamp: fixedNow))
        #expect(ev2 == .catalogUpdated(source: .brewFormula, recordCount: 10, timestamp: fixedNow))

        // Local FTS5 search must NEVER invoke `brew`.
        let vscodeResults = try service.search(query: "visual-studio-code")
        #expect(vscodeResults.first?.record.token == "visual-studio-code")
        let aliasResults = try service.search(query: "rg", kind: .formula)
        #expect(aliasResults.first?.record.token == "ripgrep")
        let cppResults = try service.search(query: "c++")
        #expect(cppResults.contains { $0.record.token == "ripgrep" })
        #expect(runner.recordedSpecs.isEmpty)
    }

    // MARK: - Multi-Batch Streaming JSON Framer (>= 450 Objects, Batch Size 200)

    @Test("Streaming JSON array framer handles >= 450 objects across tiny chunks, escapes, BOM, and errors")
    func multiBatchStreamingJSONFramer() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-stream")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build 460 formula JSON objects containing nested braces, escaped quotes, backslashes, and Unicode.
        let totalObjects = 460
        var jsonParts: [String] = []
        jsonParts.reserveCapacity(totalObjects)
        for index in 0..<totalObjects {
            let entry = """
                {"name":"pkg-\(index)","full_name":"pkg-\(index)","tap":"homebrew/core","aliases":[],"oldnames":[],"desc":"Tool \\"{\(index)}\\" \\\\ café","versions":{"stable":"1.0.\(index)"},"nested":{"ignored":"}still in string{"}}
                """
            jsonParts.append(entry)
        }
        var payloadBytes = Data([0xEF, 0xBB, 0xBF])  // UTF-8 BOM
        payloadBytes.append(Data(("[\n" + jsonParts.joined(separator: ",\n") + "\n]\n").utf8))

        // Direct framer torture test with tiny 17-byte chunk size splitting escapes, braces, and UTF-8.
        let rawFileURL = tempDir.appendingPathComponent("large_formula.json")
        try payloadBytes.write(to: rawFileURL)

        var framedCount = 0
        try BrewService.streamTopLevelJSONObjects(from: rawFileURL, source: "test", chunkSize: 17) { objData in
            framedCount += 1
            let decoded = try JSONSerialization.jsonObject(with: objData) as? [String: Any]
            #expect(decoded?["name"] != nil)
        }
        #expect(framedCount == totalObjects)

        // End-to-end syncCatalog verifying 200-record batch flushing into CatalogStore (200 + 200 + 60).
        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let frozenPayload = payloadBytes
        let fetcher = BrewStubHTTPFetcher { call, destination throws(RackError) in
            if call.url.lastPathComponent == "cask.json" {
                try writeDownloadPayload(Data("[]".utf8), to: destination)
                return HTTPDownloadResult(fileURL: destination, statusCode: 200, etag: "\"empty\"", bytesWritten: 2)
            }
            try writeDownloadPayload(frozenPayload, to: destination)
            return HTTPDownloadResult(
                fileURL: destination,
                statusCode: 200,
                etag: "\"large-460\"",
                bytesWritten: Int64(frozenPayload.count)
            )
        }
        let service = BrewService(
            paths: paths,
            commandRunner: BrewStubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: fetcher,
            catalogStore: catalogStore
        )

        let report = try await service.syncCatalog(batchSize: 200, chunkSize: 65_536)
        #expect(report.cask.recordCount == 0)
        #expect(report.formula.recordCount == totalObjects)
        #expect(try catalogStore.catalogCount(kind: .formula) == totalObjects)
        let lastRecord = try #require(try catalogStore.catalogRecord(kind: .formula, token: "pkg-459"))
        #expect(lastRecord.desc == #"Tool "{459}" \ café"#)

        // Malformed JSON array edge cases.
        let malformedCases: [String] = [
            "{}",
            "[123]",
            "[{\"name\":\"a\"} {\"name\":\"b\"}]",
            "[{\"name\":\"a\"},]",
            "[{\"name\":\"a\"}",
            "[] trailing",
            "",
        ]
        for (idx, badJSON) in malformedCases.enumerated() {
            let badURL = tempDir.appendingPathComponent("bad-\(idx).json")
            try Data(badJSON.utf8).write(to: badURL)
            #expect(throws: RackError.self) {
                try BrewService.streamTopLevelJSONObjects(from: badURL, source: "bad", chunkSize: 7) { _ in }
            }
        }

        // Missing file throws ioError.
        #expect(throws: RackError.self) {
            try BrewService.streamTopLevelJSONObjects(
                from: tempDir.appendingPathComponent("does-not-exist.json"),
                source: "missing"
            ) { _ in }
        }
    }

    // MARK: - ETag / 304 Not Modified, 6h Cooldown, Domain Binding & Error Recording

    @Test("syncCatalog enforces 6h cooldown, handles 304 responses, binds ETag to domain, and records failures")
    func cooldownETag304AndDomainBinding() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-etag")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        // Configure HOMEBREW_API_DOMAIN in brew.env to verify resolution from brew.env.
        try BrewEnvPatcher.apply(
            updates: ["HOMEBREW_API_DOMAIN": "https://mirror.example.com/api/"],
            to: paths.authoritativeBrewEnvURL
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        let caskFixture = try loadBrewFixtureData(named: "cask.json")
        let formulaFixture = try loadBrewFixtureData(named: "formula.json")
        let clockLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_765_600_000))
        let modeLock = OSAllocatedUnfairLock(initialState: "initial")

        let fetcher = BrewStubHTTPFetcher { call, destination throws(RackError) in
            let mode = modeLock.withLock { $0 }
            switch mode {
            case "initial":
                let payload = call.url.lastPathComponent == "cask.json" ? caskFixture : formulaFixture
                let etag = call.url.lastPathComponent == "cask.json" ? "\"c-1\"" : "\"f-1\""
                try writeDownloadPayload(payload, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: etag,
                    bytesWritten: Int64(payload.count)
                )
            case "notModified":
                if call.url.lastPathComponent == "cask.json" {
                    #expect(call.headers["If-None-Match"] == "\"c-1\"")
                    return HTTPDownloadResult(fileURL: destination, statusCode: 304, etag: "\"c-1\"", bytesWritten: 0)
                }
                // Simulate real EphemeralHTTPFetcher throwing HTTP 304 networkError.
                #expect(call.headers["If-None-Match"] == "\"f-1\"")
                throw .networkError(detail: "HTTP 304 for \(call.url.absoluteString).")
            case "domainChanged":
                // Old domain ETag must NOT be sent to a new API domain.
                #expect(call.headers["If-None-Match"] == nil)
                let payload = call.url.lastPathComponent == "cask.json" ? caskFixture : formulaFixture
                try writeDownloadPayload(payload, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: "\"new-domain-etag\"",
                    bytesWritten: Int64(payload.count)
                )
            case "failNetwork":
                throw .networkError(detail: "Connection timed out via http://user:secret@127.0.0.1:7890")
            default:
                try writeDownloadPayload(Data("not-valid-json".utf8), to: destination)
                return HTTPDownloadResult(fileURL: destination, statusCode: 200, etag: nil, bytesWritten: 14)
            }
        }

        let service = BrewService(
            paths: paths,
            commandRunner: BrewStubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            nowProvider: { clockLock.withLock { $0 } }
        )

        #expect(service.resolvedAPIDomain() == "https://mirror.example.com/api")

        // 1. Initial sync populates DB.
        let initialReport = try await service.syncCatalog()
        #expect(initialReport.cask.outcome == .updated)
        #expect(initialReport.formula.outcome == .updated)
        #expect(fetcher.downloadCalls.count == 2)

        // 2. Sync 1 hour later -> skipped due to 6h cooldown (0 new HTTP downloads).
        clockLock.withLock { $0 = $0.addingTimeInterval(3_600) }
        let skippedReport = try await service.syncCatalog()
        #expect(skippedReport.cask.outcome == .skippedCooldown)
        #expect(skippedReport.formula.outcome == .skippedCooldown)
        #expect(fetcher.downloadCalls.count == 2)

        // 3. Sync after 6h + 10s -> sends If-None-Match, receives 304 on both paths.
        clockLock.withLock {
            $0 = $0.addingTimeInterval(TimeInterval(StateStore.defaultBrewCatalogCooldownSeconds + 10))
        }
        modeLock.withLock { $0 = "notModified" }
        let notModifiedReport = try await service.syncCatalog()
        #expect(notModifiedReport.cask.outcome == .notModified)
        #expect(notModifiedReport.cask.recordCount == 6)
        #expect(notModifiedReport.formula.outcome == .notModified)
        #expect(notModifiedReport.formula.recordCount == 10)
        #expect(fetcher.downloadCalls.count == 4)

        // 4. Changing API domain ignores cooldown & omits prior domain's ETag.
        modeLock.withLock { $0 = "domainChanged" }
        let domainReport = try await service.syncCatalog(apiDomainOverride: "https://other.example.com/api/")
        #expect(domainReport.apiDomain == "https://other.example.com/api")
        #expect(domainReport.cask.outcome == .updated)
        #expect(domainReport.formula.outcome == .updated)

        // 5. Network failure records redacted lastError and preserves prior catalog.
        modeLock.withLock { $0 = "failNetwork" }
        await #expect(throws: RackError.self) {
            _ = try await service.syncCatalog(force: true, apiDomainOverride: "https://other.example.com/api")
        }
        let failedState = try #require(try catalogStore.syncState(for: .brewCask))
        let lastError = try #require(failedState.lastError)
        #expect(!lastError.contains("secret"))
        #expect(try catalogStore.catalogCount(kind: .cask) == 6)

        // 6. Decode failure records lastError and rolls back staging swap cleanly.
        modeLock.withLock { $0 = "failDecode" }
        await #expect(throws: RackError.self) {
            _ = try await service.syncCatalog(force: true, apiDomainOverride: "https://other.example.com/api")
        }
        #expect(try catalogStore.catalogCount(kind: .cask) == 6)
    }

    // MARK: - Installed Inventory & Detail

    @Test("refreshInstalledInventory respects 32MB limit and custom HOMEBREW_CASK_OPTS --appdir")
    func refreshInstalledInventoryAndDetail() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-inv")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(
            root: tempDir,
            environment: [
                "HOMEBREW_CASK_OPTS": "--appdir=~/CustomApps",
                "HOMEBREW_API_DOMAIN": "https://env.example.com/api",
            ]
        )
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_610_000)

        let installedFixture = try loadBrewFixtureData(named: "brew_info_installed.json")
        let runner = BrewStubCommandRunner { spec throws(RackError) in
            #expect(spec.outputByteLimit == CommandSpec.defaultOutputByteLimit)
            return CommandOutput(exitCode: 0, stdout: installedFixture, stderr: Data(), durationMS: 120)
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        #expect(service.resolvedAPIDomain() == "https://env.example.com/api")

        let records = try await service.refreshInstalledInventory()
        #expect(records.count == 5)

        let jq = try #require(try catalogStore.installedRecord(kind: .formula, token: "jq"))
        #expect(jq.installedVersion == "1.8.2")
        #expect(!jq.outdated)

        let uv = try #require(try catalogStore.installedRecord(kind: .formula, token: "uv"))
        #expect(uv.installedVersion == "0.13.14")
        #expect(uv.outdated)

        let expectedAppDir = tempDir.appendingPathComponent("CustomApps", isDirectory: true).standardizedFileURL.path
        let cot = try #require(try catalogStore.installedRecord(kind: .cask, token: "coteditor"))
        #expect(cot.appPaths == ["\(expectedAppDir)/CotEditor.app"])

        let vscode = try #require(try catalogStore.installedRecord(kind: .cask, token: "visual-studio-code"))
        #expect(vscode.appPaths == ["\(expectedAppDir)/Visual Studio Code.app"])
        #expect(vscode.outdated)

        let zoom = try #require(try catalogStore.installedRecord(kind: .cask, token: "zoom"))
        #expect(zoom.appPaths.isEmpty)

        let syncState = try #require(try catalogStore.syncState(for: .brewInstalled))
        #expect(syncState.recordCount == 5)
        #expect(syncState.durationMS == 120)

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .brewInventoryChanged(timestamp: fixedNow))

        // Detail query for formula, cask, auto-kind, and invalid target rejection.
        let formulaDetail = try await service.detail(token: "jq", kind: .formula)
        #expect(formulaDetail.token == "jq")
        #expect(formulaDetail.dependencies == ["oniguruma"])

        let caskDetail = try await service.detail(token: "coteditor", kind: .cask)
        #expect(caskDetail.kind == .cask)
        #expect(caskDetail.appPaths == ["\(expectedAppDir)/CotEditor.app"])

        let autoDetail = try await service.detail(token: "jq")
        #expect(autoDetail.kind == .formula)

        await #expect(throws: RackError.self) {
            _ = try await service.detail(token: "--evil-flag")
        }
    }

    // MARK: - Outdated, Vulns (Exit 1), Doctor (Exit 1 + Plain-Text Fallback)

    @Test("outdatedSummary, vulnsSummary, and doctorReport handle exit 1 JSON and plain-text fallback")
    func diagnosticsAndOutdatedSummaries() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-diag")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_620_000)

        let vulnsFixture = try loadBrewFixtureData(named: "brew_vulns_exit1.json")
        let doctorFixture = try loadBrewFixtureData(named: "brew_doctor_exit1.json")
        let outdatedJSON = Data(
            """
            {
              "formulae": [{"name":"uv","installed_versions":["0.13.14"],"current_version":"0.13.15","pinned":false}],
              "casks": [{"name":"visual-studio-code","installed_versions":"1.104.2","current_version":"1.105.0"}]
            }
            """.utf8
        )

        let doctorModeLock = OSAllocatedUnfairLock(initialState: "json")

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            guard let subcommand = spec.arguments.first else {
                throw .commandFailed(command: "brew", exitCode: 1, stderrSummary: "missing subcommand")
            }
            switch subcommand {
            case "outdated":
                #expect(spec.acceptedExitCodes == [0, 1])
                return CommandOutput(exitCode: 0, stdout: outdatedJSON, stderr: Data(), durationMS: 45)
            case "vulns":
                #expect(spec.acceptedExitCodes == [0, 1])
                return CommandOutput(exitCode: 1, stdout: vulnsFixture, stderr: Data(), durationMS: 800)
            case "doctor":
                #expect(spec.acceptedExitCodes == [0, 1])
                let mode = doctorModeLock.withLock { $0 }
                if spec.arguments.contains("--json") {
                    switch mode {
                    case "json":
                        return CommandOutput(exitCode: 1, stdout: doctorFixture, stderr: Data(), durationMS: 300)
                    case "fallbackWarnings":
                        throw .commandFailed(
                            command: "brew doctor --json", exitCode: 2, stderrSummary: "invalid option")
                    default:
                        return CommandOutput(exitCode: 1, stdout: Data("not-json".utf8), stderr: Data(), durationMS: 50)
                    }
                } else {
                    if mode == "fallbackWarnings" {
                        let plain = """
                            Please note that these warnings are just used to help the Homebrew maintainers.
                            Warning: Unbrewed header files were found in /usr/local/include.
                            Warning: Your CLT is out of date.
                            Run softwareupdate to update.
                            """
                        return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data(plain.utf8), durationMS: 120)
                    }
                    return CommandOutput(
                        exitCode: 0,
                        stdout: Data("Your system is ready to brew.\n".utf8),
                        stderr: Data(),
                        durationMS: 80
                    )
                }
            default:
                throw .commandFailed(command: subcommand, exitCode: 1, stderrSummary: "unexpected")
            }
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // 1. Outdated summary decodes both array and scalar cask installed_versions.
        let outdated = try await service.outdatedSummary()
        #expect(outdated.totalCount == 2)
        #expect(outdated.formulae.first?.name == "uv")
        #expect(outdated.casks.first?.installedVersions == ["1.104.2"])

        // 2. Vulns exit 1 JSON parsed, SWR snapshot stored, diagnosticsUpdated published.
        let vulns = try await service.vulnsSummary(severity: "high", fixAvailableOnly: true)
        #expect(!vulns.ok)
        #expect(vulns.checked == 48)
        #expect(vulns.highSeverityFixableCount == 2)
        #expect(vulns.findings.count == 2)
        let vulnsSnap = try #require(try service.cachedDiagnosticSnapshot(for: .brewVulns))
        #expect(!vulnsSnap.ok)

        // 3. Doctor exit 1 JSON parsed with ANSI stripped, SWR snapshot stored.
        let doctorJSON = try await service.doctorReport()
        #expect(!doctorJSON.ok)
        #expect(!doctorJSON.usedPlainTextFallback)
        #expect(doctorJSON.findings.count == 2)
        #expect(!(doctorJSON.findings[1].remediation?.text.contains("\u{1B}") ?? true))

        // 4. Doctor fallback to plain-text warnings when `--json` fails.
        doctorModeLock.withLock { $0 = "fallbackWarnings" }
        let doctorPlainWarn = try await service.doctorReport()
        #expect(!doctorPlainWarn.ok)
        #expect(doctorPlainWarn.usedPlainTextFallback)
        #expect(doctorPlainWarn.findings.count == 3)

        // 5. Doctor fallback to plain-text healthy output when `--json` returns invalid JSON.
        doctorModeLock.withLock { $0 = "fallbackHealthy" }
        let doctorPlainOK = try await service.doctorReport()
        #expect(doctorPlainOK.ok)
        #expect(doctorPlainOK.usedPlainTextFallback)
        #expect(doctorPlainOK.findings.isEmpty)

        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .diagnosticsUpdated(source: .brewVulns, ok: false, timestamp: fixedNow))
        #expect(await iterator.next() == .diagnosticsUpdated(source: .brewDoctor, ok: false, timestamp: fixedNow))
        #expect(await iterator.next() == .diagnosticsUpdated(source: .brewDoctor, ok: false, timestamp: fixedNow))
        #expect(await iterator.next() == .diagnosticsUpdated(source: .brewDoctor, ok: true, timestamp: fixedNow))
    }

    // MARK: - Two-Stage Plan & Execute (Guardrail Redirect, Elevation, Proxy, CaskInventoryChanged)

    @Test("plan and execute enforce RuntimeGuardrail, elevation pre-detection, proxy env, and CaskInventoryChanged")
    func twoStagePlanAndExecute() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-mutate")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        try FileManager.default.createDirectory(at: paths.homebrewPrefixURL, withIntermediateDirectories: true)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_630_000)

        // Configure manual proxy via ProxySyncService so BrewService injects proxy env.
        try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": "http://127.0.0.1:7890",
                "https_proxy": "http://127.0.0.1:7890",
            ],
            to: paths.authoritativeBrewEnvURL
        )
        try stateStore.setProxyMode(.manual)

        let installedFixture = try loadBrewFixtureData(named: "brew_info_installed.json")
        let zoomInfoJSON = Data(
            """
            {"formulae":[],"casks":[{"token":"zoom","artifacts":[{"pkg":["zoomusInstallerFull.pkg"]},{"uninstall":[{"script":{"executable":"/bin/rm","sudo":true}}]}]}]}
            """.utf8
        )
        let installerCaskInfoJSON = Data(
            """
            {"formulae":[],"casks":[{"token":"corp-vpn-agent","artifacts":[{"installer":[{"manual":"Install.app"}]}]}]}
            """.utf8
        )
        let coteditorInfoJSON = Data(
            """
            {"formulae":[],"casks":[{"token":"coteditor","artifacts":[{"app":["CotEditor.app"]}]}]}
            """.utf8
        )
        let postUninstallInventoryJSON = Data(
            """
            {"formulae":[],"casks":[]}
            """.utf8
        )

        let inventoryModeLock = OSAllocatedUnfairLock(initialState: "installed")

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["info", "--installed", "--json=v2"] {
                let mode = inventoryModeLock.withLock { $0 }
                let data = (mode == "empty") ? postUninstallInventoryJSON : installedFixture
                return CommandOutput(exitCode: 0, stdout: data, stderr: Data(), durationMS: 30)
            }
            if spec.arguments == ["info", "--cask", "zoom", "--json=v2"] {
                return CommandOutput(exitCode: 0, stdout: zoomInfoJSON, stderr: Data(), durationMS: 10)
            }
            if spec.arguments == ["info", "--cask", "corp-vpn-agent", "--json=v2"] {
                return CommandOutput(exitCode: 0, stdout: installerCaskInfoJSON, stderr: Data(), durationMS: 10)
            }
            if spec.arguments == ["info", "--cask", "coteditor", "--json=v2"] {
                return CommandOutput(exitCode: 0, stdout: coteditorInfoJSON, stderr: Data(), durationMS: 10)
            }
            if spec.arguments.contains("--dry-run") {
                let target = spec.arguments.last ?? "pkg"
                let text =
                    "==> Would install 1 formula:\n\(target) 1.0.0\n==> Would install 1 dependency:\noniguruma 6.9.10\n"
                return CommandOutput(exitCode: 0, stdout: Data(text.utf8), stderr: Data(), durationMS: 20)
            }
            return CommandOutput(exitCode: 0, stdout: Data("OK\n".utf8), stderr: Data(), durationMS: 40)
        }

        let proxyService = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore
        )

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxyService,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            nowProvider: { fixedNow }
        )

        // 1. RuntimeGuardrail blocks direct formula install of `node@22` unless bypassed.
        let redirectPlan = try await service.plan(action: .install, kind: .formula, target: "node@22")
        #expect(redirectPlan.shouldRedirectToVfox)
        #expect(redirectPlan.guardrailClassification?.vfoxPlugin == "nodejs")
        #expect(runner.recordedSpecs.isEmpty)

        await #expect(throws: RackError.self) {
            _ = try await service.execute(plan: redirectPlan)
        }

        // Bypassing guardrail runs --dry-run and allows execution.
        let bypassedPlan = try await service.plan(
            action: .install,
            kind: .formula,
            target: "node@22",
            bypassRuntimeGuardrail: true
        )
        #expect(!bypassedPlan.shouldRedirectToVfox)
        #expect(bypassedPlan.guardrailBypassed)
        #expect(bypassedPlan.affectedPackages == ["node@22", "oniguruma"])

        // 2. Non-elevated formula mutation via CommandRunner injects HOMEBREW_NO_ASK=1 & proxy env.
        let jqPlan = try await service.plan(action: .install, kind: .formula, target: "jq")
        #expect(!jqPlan.requiresElevation)
        let jqResult = try await service.execute(plan: jqPlan)
        #expect(!jqResult.usedInteractiveRunner)
        #expect(jqResult.caskInventoryEvent == nil)
        let jqExecSpec = try #require(runner.recordedSpecs.first { $0.arguments == ["install", "jq"] })
        #expect(jqExecSpec.environmentAdditions["HOMEBREW_NO_ASK"] == "1")
        #expect(jqExecSpec.environmentAdditions["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(jqExecSpec.environmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)

        // 3. Elevation pre-detection for pkg + uninstall.sudo and installer casks.
        let zoomPlan = try await service.plan(action: .install, kind: .cask, target: "zoom")
        #expect(zoomPlan.requiresElevation)
        #expect(zoomPlan.elevationReasons.contains("cask_pkg_artifact"))
        #expect(zoomPlan.elevationReasons.contains("cask_uninstall_sudo"))

        let vpnPlan = try await service.plan(action: .install, kind: .cask, target: "corp-vpn-agent")
        #expect(vpnPlan.requiresElevation)
        #expect(vpnPlan.elevationReasons.contains("cask_installer_artifact"))

        // Executing elevated plan without interactiveRunner throws sudoRequired.
        await #expect(throws: RackError.sudoRequired(package: "zoom")) {
            _ = try await service.execute(plan: zoomPlan, interactiveRunner: nil)
        }

        // Executing elevated cask plan WITH interactiveRunner succeeds & broadcasts CaskInventoryChanged.
        let interactiveRunner = BrewStubInteractiveRunner { spec in
            #expect(spec.requiresElevationHint)
            #expect(spec.environmentAdditions["HOMEBREW_NO_ASK"] == "1")
            #expect(spec.environmentAdditions["HTTP_PROXY"] == "http://127.0.0.1:7890")
            #expect(spec.environmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)
            return InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 250)
        }
        // Clear pre-existing casks in catalogStore so diff detects installed casks.
        try catalogStore.replaceInstalledInventory([])
        let zoomExec = try await service.execute(plan: zoomPlan, interactiveRunner: interactiveRunner)
        #expect(zoomExec.usedInteractiveRunner)
        #expect(zoomExec.caskInventoryEvent?.installedTokens.contains("zoom") == true)

        // Uninstall cask broadcasts uninstalledTokens in CaskInventoryChanged.
        let cotUninstallPlan = try await service.plan(action: .uninstall, kind: .cask, target: "coteditor")
        inventoryModeLock.withLock { $0 = "empty" }
        let cotUninstallExec = try await service.execute(plan: cotUninstallPlan)
        #expect(cotUninstallExec.caskInventoryEvent?.uninstalledTokens.contains("coteditor") == true)

        // Cancelled interactive run returns wasCancelled=true without throwing.
        let cancelRunner = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 130, wasCancelled: true, durationMS: 50)
        }
        let cancelledExec = try await service.execute(plan: zoomPlan, interactiveRunner: cancelRunner)
        #expect(cancelledExec.wasCancelled)

        // Failing interactive run throws commandFailed.
        let failRunner = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 1, wasCancelled: false, durationMS: 50)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.execute(plan: zoomPlan, interactiveRunner: failRunner)
        }

        // Non-writable prefix triggers elevation pre-detection even for formulas.
        let readOnlyService = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in false }
        )
        let roPlan = try await readOnlyService.plan(action: .upgrade, kind: .formula, target: "jq")
        #expect(roPlan.requiresElevation)
        #expect(roPlan.elevationReasons.contains("brew_prefix_not_writable"))

        // Drain event stream to confirm CaskInventoryChanged arrived.
        var sawCaskChanged = false
        var iterator = stream.makeAsyncIterator()
        for _ in 0..<12 {
            guard let event = await iterator.next() else { break }
            if case .caskInventoryChanged = event {
                sawCaskChanged = true
                break
            }
        }
        #expect(sawCaskChanged)
    }

    // MARK: - Non-Proxy brew.env Settings

    @Test("brew.env settings read/write manages recommended and advanced keys and blocks proxy keys")
    func nonProxyBrewEnvSettings() throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-env-settings")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        // Seed brew.env with a proxy key and custom non-proxy key.
        try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": "http://127.0.0.1:7890",
                "CUSTOM_BREW_FLAG": "enabled",
            ],
            to: paths.authoritativeBrewEnvURL
        )

        let service = BrewService(
            paths: paths,
            commandRunner: BrewStubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore
        )

        // Apply recommended + advanced settings.
        var settings = BrewEnvironmentSettings.recommendedDefaults
        settings.noAsk = true
        settings.downloadConcurrency = "auto"
        settings.apiDomain = "https://custom.brew.example/api"
        let patchResult = try service.applyBrewEnvSettings(settings)
        #expect(patchResult.didModifyFile)
        #expect(patchResult.backupURL != nil)

        let readBack = try service.readBrewEnvSettings()
        #expect(readBack.noEnvHints)
        #expect(readBack.cleanupMaxAgeDays == 14)
        #expect(readBack.autoUpdateSeconds == 86_400)
        #expect(readBack.noAsk)
        #expect(!readBack.noAutoUpdate)
        #expect(readBack.downloadConcurrency == "auto")
        #expect(readBack.apiDomain == "https://custom.brew.example/api")
        #expect(readBack.additionalNonProxyEntries["CUSTOM_BREW_FLAG"] == "enabled")
        #expect(readBack.additionalNonProxyEntries["http_proxy"] == nil)

        // Existing proxy line must remain untouched!
        let rawEntries = try BrewEnvPatcher.readEntries(from: paths.authoritativeBrewEnvURL)
        #expect(rawEntries["http_proxy"] == "http://127.0.0.1:7890")

        // Turning off a flag deletes the key cleanly (never writes KEY="").
        settings.noEnvHints = false
        settings.noAsk = false
        _ = try service.applyBrewEnvSettings(settings)
        let afterDisable = try BrewEnvPatcher.readEntries(from: paths.authoritativeBrewEnvURL)
        #expect(afterDisable["HOMEBREW_NO_ENV_HINTS"] == nil)
        #expect(afterDisable["HOMEBREW_NO_ASK"] == nil)

        // Proxy keys are strictly rejected so ProxySyncService remains sole proxy owner.
        for proxyKey in ["http_proxy", "HTTPS_PROXY", "all_proxy", "no_proxy", "ftp_proxy"] {
            #expect(throws: RackError.forbiddenEnvVarOverwrite(name: proxyKey)) {
                _ = try service.updateBrewEnvSettings([proxyKey: "http://127.0.0.1:8080"])
            }
        }

        // Invalid identifiers are rejected.
        #expect(throws: RackError.invalidEnvVarName(name: "123_INVALID")) {
            _ = try service.updateBrewEnvSettings(["123_INVALID": "1"])
        }
        #expect(throws: RackError.invalidEnvVarName(name: "BAD-KEY")) {
            _ = try service.updateBrewEnvSettings(["BAD-KEY": "1"])
        }
    }

    // MARK: - Edge Cases, Artifact Resolution, Fallback Paths & DTO Round-Trips

    @Test(
        "BrewService covers detail/outdated/vulns errors, artifact path variants, catalog elevation fallback, and DTOs")
    func edgeCasesArtifactsAndDTORoundTrips() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-edges")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        try stateStore.setProxyMode(.disabled)

        // Seed catalog with a pkg cask and normal cask to test elevation fallback when `brew info` fails.
        try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: [
                BrewCatalogRecord(kind: .cask, token: "offline-pkg", hasPkgArtifact: true),
                BrewCatalogRecord(kind: .cask, token: "offline-app", hasPkgArtifact: false),
            ]
        )

        let modeLock = OSAllocatedUnfairLock(initialState: "emptyInfo")
        let runner = BrewStubCommandRunner { spec throws(RackError) in
            let mode = modeLock.withLock { $0 }
            if spec.arguments.first == "info" {
                switch mode {
                case "emptyInfo":
                    return CommandOutput(
                        exitCode: 0, stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8), stderr: Data(), durationMS: 5)
                case "caskOnly":
                    let caskJSON = Data(
                        """
                        {"formulae":[],"casks":[{"token":"coteditor","name":["CotEditor"],"artifacts":[{"app":["CotEditor.app"]}]}]}
                        """.utf8
                    )
                    return CommandOutput(exitCode: 0, stdout: caskJSON, stderr: Data(), durationMS: 5)
                case "failInfo":
                    throw .commandFailed(command: "brew info", exitCode: 1, stderrSummary: "offline")
                default:
                    return CommandOutput(exitCode: 0, stdout: Data("not-json".utf8), stderr: Data(), durationMS: 5)
                }
            }
            if spec.arguments.first == "outdated" {
                if mode == "emptyExit1" {
                    return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data("err".utf8), durationMS: 5)
                }
                let data = Data(
                    """
                    {"formulae":[],"casks":[{"name":"app-a","installed_versions":["1.0","1.1"],"current_version":"2.0"},{"name":"app-b","current_version":"3.0"}]}
                    """.utf8
                )
                return CommandOutput(exitCode: 1, stdout: data, stderr: Data(), durationMS: 5)
            }
            if spec.arguments.first == "vulns" {
                return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data(), durationMS: 5)
            }
            if spec.arguments.contains("--dry-run") {
                if spec.arguments.first == "uninstall" {
                    return CommandOutput(
                        exitCode: 0,
                        stdout: Data("Would uninstall Cask offline-app\n".utf8),
                        stderr: Data(),
                        durationMS: 5
                    )
                }
                return CommandOutput(
                    exitCode: 0, stdout: Data("No packages listed\n".utf8), stderr: Data(), durationMS: 5)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }

        let proxyService = ProxySyncService(paths: paths, commandRunner: runner, stateStore: stateStore)
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, destination throws(RackError) in
                try writeDownloadPayload(Data("[]".utf8), to: destination)
                return HTTPDownloadResult(fileURL: destination, statusCode: 200, bytesWritten: 2)
            },
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxyService
        )

        // 1. detail() error branches and cask auto-detection.
        await #expect(throws: RackError.self) {
            _ = try await service.detail(token: "missing", kind: .formula)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.detail(token: "missing", kind: .cask)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.detail(token: "missing", kind: nil)
        }
        modeLock.withLock { $0 = "caskOnly" }
        let autoCask = try await service.detail(token: "coteditor", kind: nil)
        #expect(autoCask.kind == .cask)

        modeLock.withLock { $0 = "badJSON" }
        await #expect(throws: RackError.self) {
            _ = try await service.detail(token: "bad")
        }

        // 2. outdatedSummary with targets, array + omitted installed_versions, invalid target, and exit-1 empty stdout.
        let outdatedWithTarget = try await service.outdatedSummary(targets: ["app-a"])
        #expect(outdatedWithTarget.casks.count == 2)
        #expect(outdatedWithTarget.casks[0].installedVersions == ["1.0", "1.1"])
        #expect(outdatedWithTarget.casks[1].installedVersions.isEmpty)
        await #expect(throws: RackError.self) {
            _ = try await service.outdatedSummary(targets: ["--evil"])
        }
        modeLock.withLock { $0 = "emptyExit1" }
        await #expect(throws: RackError.self) {
            _ = try await service.outdatedSummary()
        }

        // 3. vulnsSummary exit-1 empty stdout throws commandFailed.
        await #expect(throws: RackError.self) {
            _ = try await service.vulnsSummary()
        }

        // 4. syncCatalog with explicit proxyConfig, proxySyncService default, and invalid API domain.
        _ = try await service.syncCatalog(force: true, proxyConfig: ProxyConfig(mode: .disabled))
        _ = try await service.syncCatalog(force: true)
        await #expect(throws: RackError.self) {
            _ = try await service.syncCatalog(force: true, apiDomainOverride: "http://bad host with spaces")
        }

        // 5. Elevation fallback via CatalogStore when `brew info --cask` fails + dry-run uninstall Cask line parsing.
        try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: [
                BrewCatalogRecord(kind: .cask, token: "offline-pkg", hasPkgArtifact: true),
                BrewCatalogRecord(kind: .cask, token: "offline-app", hasPkgArtifact: false),
            ]
        )
        modeLock.withLock { $0 = "failInfo" }
        try FileManager.default.createDirectory(at: paths.homebrewPrefixURL, withIntermediateDirectories: true)
        let pkgFallbackPlan = try await service.plan(action: .install, kind: .cask, target: "offline-pkg")
        #expect(pkgFallbackPlan.requiresElevation)
        #expect(pkgFallbackPlan.elevationReasons == ["cask_pkg_artifact"])
        #expect(pkgFallbackPlan.affectedPackages == ["offline-pkg"])

        let appFallbackPlan = try await service.plan(action: .uninstall, kind: .cask, target: "offline-app")
        #expect(!appFallbackPlan.requiresElevation)
        #expect(appFallbackPlan.affectedPackages == ["offline-app"])

        // 6. Cask execution fallback event branches (install, upgrade, uninstall when inventory diff is identical).
        modeLock.withLock { $0 = "emptyInfo" }
        for action in [BrewMutationAction.install, .upgrade, .uninstall] {
            let plan = BrewMutationPlan(
                action: action,
                kind: .cask,
                target: "same-cask",
                arguments: [action.rawValue, "--cask", "same-cask"]
            )
            let result = try await service.execute(plan: plan)
            let ev = try #require(result.caskInventoryEvent)
            switch action {
            case .install:
                #expect(ev.installedTokens == ["same-cask"])
            case .upgrade:
                #expect(ev.upgradedTokens == ["same-cask"])
            case .uninstall:
                #expect(ev.uninstalledTokens == ["same-cask"])
            }
        }

        // 7. Artifact extraction & JSONValue variants (string, number, bool, null, tilde/absolute/relative targets).
        let artifactsData = Data(
            """
            [
              {"app": "Single.app"},
              {"app": ["Sub/Nested.app", 123, {"target": "~/MyApps/Tilde.app"}]},
              {"app": ["Abs.app"], "target": "/opt/custom/Abs.app"},
              {"app": ["Plain.app"]},
              {"app": []},
              {"uninstall": [{"sudo": false, "count": 2, "note": null}]},
              "non-object-ignored"
            ]
            """.utf8
        )
        let decodedArtifacts = try JSONDecoder().decode([JSONValue].self, from: artifactsData)
        let extractedApps = BrewService.extractCaskAppPaths(from: decodedArtifacts, paths: paths)
        #expect(extractedApps.contains(paths.homebrewCaskAppDirURL.appendingPathComponent("Single.app").path))
        #expect(extractedApps.contains(tempDir.appendingPathComponent("MyApps/Tilde.app").path))
        #expect(extractedApps.contains("/opt/custom/Abs.app"))
        #expect(extractedApps.contains(paths.homebrewCaskAppDirURL.appendingPathComponent("Plain.app").path))
        #expect(BrewService.elevationReasons(forCaskArtifacts: decodedArtifacts).isEmpty)

        // 8. DTO initializers and Codable / Equatable round-trips.
        let encoder = ActionPlan.makeJSONEncoder()
        let decoder = ActionPlan.makeJSONDecoder()
        let now = Date(timeIntervalSince1970: 1_765_600_000)

        let outdatedDTO = BrewOutdatedSummary(
            formulae: [BrewOutdatedFormula(name: "jq", installedVersions: ["1.7"], currentVersion: "1.8")],
            casks: [BrewOutdatedCask(name: "ghostty", installedVersions: ["1.1"], currentVersion: "1.2")]
        )
        #expect(try decoder.decode(BrewOutdatedSummary.self, from: encoder.encode(outdatedDTO)) == outdatedDTO)

        let vulnsDTO = BrewVulnsReport(
            findings: [
                BrewVulnerabilityFinding(
                    formula: "jq",
                    version: "1.7",
                    vulnerabilities: [BrewVulnerabilityEntry(id: "CVE-1", severity: "HIGH", fixedVersions: ["1.8"])]
                )
            ],
            checked: 1,
            updatedAt: now
        )
        #expect(try decoder.decode(BrewVulnsReport.self, from: encoder.encode(vulnsDTO)) == vulnsDTO)

        let doctorDTO = BrewDoctorReport(
            ok: false,
            findings: [BrewDoctorFinding(text: "warn", remediation: BrewDoctorRemediation(commands: ["brew cleanup"]))],
            updatedAt: now
        )
        #expect(try decoder.decode(BrewDoctorReport.self, from: encoder.encode(doctorDTO)) == doctorDTO)

        let syncReport = BrewCatalogSyncReport(
            apiDomain: BrewService.defaultAPIDomain,
            cask: BrewCatalogSourceSyncResult(
                source: .brewCask, endpointURL: "u1", outcome: .updated, recordCount: 1, durationMS: 1),
            formula: BrewCatalogSourceSyncResult(
                source: .brewFormula, endpointURL: "u2", outcome: .notModified, recordCount: 2, durationMS: 2),
            durationMS: 3
        )
        #expect(try decoder.decode(BrewCatalogSyncReport.self, from: encoder.encode(syncReport)) == syncReport)

        let detailDTO = BrewPackageDetail(
            kind: .formula, token: "jq", fullName: "jq", displayName: "jq", tap: "homebrew/core")
        #expect(try decoder.decode(BrewPackageDetail.self, from: encoder.encode(detailDTO)) == detailDTO)

        let settingsDTO = BrewEnvironmentSettings(noEnvHints: true, additionalNonProxyEntries: ["EXTRA_KEY": "val"])
        #expect(try decoder.decode(BrewEnvironmentSettings.self, from: encoder.encode(settingsDTO)) == settingsDTO)
        let settingsPatch = try service.applyBrewEnvSettings(settingsDTO)
        #expect(settingsPatch.updatedContent.contains("EXTRA_KEY=val"))
    }
}

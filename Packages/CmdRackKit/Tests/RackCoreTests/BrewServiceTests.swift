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

    typealias DownloadHandler = @Sendable (DownloadCall, URL) async throws(RackError) -> HTTPDownloadResult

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
        return try await downloadHandler(call, destinationURL)
    }
}

private func drainBrewEvents(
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

        let events = await drainBrewEvents(from: eventStream, finishing: eventBus)
        #expect(
            events == [
                .catalogUpdated(source: .brewCask, recordCount: 6, timestamp: fixedNow),
                .catalogUpdated(source: .brewFormula, recordCount: 10, timestamp: fixedNow),
            ]
        )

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

        let events = await drainBrewEvents(from: stream, finishing: eventBus)
        #expect(events == [.brewInventoryChanged(timestamp: fixedNow)])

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

        // 2. Unfiltered vulns exit 1 JSON parsed (including patched advisory objects & empty unscanned map),
        //    SWR snapshot stored, diagnosticsUpdated published.
        let vulns = try await service.vulnsSummary()
        #expect(!vulns.ok)
        #expect(vulns.checked == 48)
        #expect(vulns.highSeverityFixableCount == 2)
        #expect(vulns.findings.count == 2)
        #expect(vulns.findings[0].patched == ["CVE-2026-09999"])
        #expect(vulns.findings[0].patchedAdvisories.first?.id == "CVE-2026-09999")
        #expect(vulns.unscannedFormulae.isEmpty)
        #expect(vulns.unscannedFormulaeReasons.isEmpty)
        let vulnsSnap = try #require(try service.cachedDiagnosticSnapshot(for: .brewVulns))
        #expect(!vulnsSnap.ok)

        // Filtered vulnsSummary returns results without overwriting global snapshot or publishing extra event.
        let filteredVulns = try await service.vulnsSummary(severity: "high", fixAvailableOnly: true)
        #expect(filteredVulns.findings.count == 2)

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

        let events = await drainBrewEvents(from: stream, finishing: eventBus)
        #expect(
            events == [
                .diagnosticsUpdated(source: .brewVulns, ok: false, timestamp: fixedNow),
                .diagnosticsUpdated(source: .brewDoctor, ok: false, timestamp: fixedNow),
                .diagnosticsUpdated(source: .brewDoctor, ok: false, timestamp: fixedNow),
                .diagnosticsUpdated(source: .brewDoctor, ok: true, timestamp: fixedNow),
            ]
        )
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

        // Finish bus and drain event stream cleanly to confirm CaskInventoryChanged arrived.
        let allEvents = await drainBrewEvents(from: stream, finishing: eventBus)
        let sawCaskChanged = allEvents.contains { event in
            if case .caskInventoryChanged = event { return true }
            return false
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
                        {"formulae":[],"casks":[{"token":"coteditor","name":["CotEditor"],"version":"5.1.0","installed":"5.1.0","artifacts":[{"app":["CotEditor.app"]}]}]}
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

        // When `brew info --cask` fails during uninstall, conservatively require elevation because uninstall sudo cannot be verified.
        let appFallbackPlan = try await service.plan(action: .uninstall, kind: .cask, target: "offline-app")
        #expect(appFallbackPlan.requiresElevation)
        #expect(appFallbackPlan.elevationReasons == ["cask_uninstall_elevation_unverified"])
        #expect(appFallbackPlan.affectedPackages == ["offline-app"])

        // When live `brew info --cask` succeeds with no sudo/pkg/installer artifacts, uninstall does not require elevation.
        modeLock.withLock { $0 = "caskOnly" }
        let liveCaskUninstallPlan = try await service.plan(action: .uninstall, kind: .cask, target: "coteditor")
        #expect(!liveCaskUninstallPlan.requiresElevation)
        #expect(liveCaskUninstallPlan.elevationReasons.isEmpty)

        // 6. Cask execution suppresses fabricated diff events when before/after cask inventories are identical,
        //    and emits `upgradedTokens` when an actual version bump is observed.
        modeLock.withLock { $0 = "emptyInfo" }
        for action in [BrewMutationAction.install, .upgrade, .uninstall] {
            let plan = BrewMutationPlan(
                action: action,
                kind: .cask,
                target: "same-cask",
                arguments: [action.rawValue, "--cask", "same-cask"]
            )
            let result = try await service.execute(plan: plan)
            #expect(result.inventoryRefreshSucceeded)
            #expect(result.inventoryRefreshError == nil)
            #expect(result.caskInventoryEvent == nil)
        }
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.0.0"
            )
        ])
        modeLock.withLock { $0 = "caskOnly" }
        let upgradePlan = BrewMutationPlan(
            action: .upgrade,
            kind: .cask,
            target: "coteditor",
            arguments: ["upgrade", "--cask", "coteditor"]
        )
        let upgradeResult = try await service.execute(plan: upgradePlan)
        #expect(upgradeResult.caskInventoryEvent?.upgradedTokens == ["coteditor"])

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

        // Seed an unmanaged entry, then verify `applyBrewEnvSettings` leaves unmanaged keys untouched (#7).
        _ = try service.updateBrewEnvSettings(["PREEXISTING_KEY": "keep"])
        let settingsDTO = BrewEnvironmentSettings(noEnvHints: true, additionalNonProxyEntries: ["EXTRA_KEY": "val"])
        #expect(try decoder.decode(BrewEnvironmentSettings.self, from: encoder.encode(settingsDTO)) == settingsDTO)
        let settingsPatch = try service.applyBrewEnvSettings(settingsDTO)
        #expect(!settingsPatch.updatedContent.contains("EXTRA_KEY=val"))
        #expect(settingsPatch.updatedContent.contains("PREEXISTING_KEY=keep"))
    }

    // MARK: - CodeRabbit Hardening Regressions (#1-#15)

    @Test(
        "vulnsSummary decodes patched advisory objects, unscanned map, incomplete ok=false, and isolates filtered runs")
    func vulnsSchemaAndFilteredCacheIsolation() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-vulns-hardening")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_625_000)

        let incompleteJSON = Data(
            """
            {
              "findings": [],
              "checked": 10,
              "complete": false,
              "outdated_without_sbom": [],
              "skipped_formulae": [],
              "unscanned_formulae": {
                "zeta-tool": "missing sbom",
                "alpha-tool": "head build"
              }
            }
            """.utf8
        )
        let filteredCleanJSON = Data(
            """
            {
              "findings": [],
              "checked": 1,
              "complete": true,
              "unscanned_formulae": {}
            }
            """.utf8
        )
        let legacyShapesJSON = Data(
            """
            {
              "findings": [
                {
                  "formula": "legacy-lib",
                  "version": "1.0.0",
                  "vulnerabilities": [],
                  "patched": ["CVE-2025-00001"]
                }
              ],
              "checked": 1,
              "complete": true,
              "unscanned_formulae": ["legacy-unscanned"]
            }
            """.utf8
        )

        let modeLock = OSAllocatedUnfairLock(initialState: "incomplete")
        let runner = BrewStubCommandRunner { spec throws(RackError) in
            let mode = modeLock.withLock { $0 }
            if spec.arguments.contains("--severity") || spec.arguments.contains("--fix-available") {
                return CommandOutput(exitCode: 0, stdout: filteredCleanJSON, stderr: Data(), durationMS: 10)
            }
            switch mode {
            case "incomplete":
                return CommandOutput(exitCode: 0, stdout: incompleteJSON, stderr: Data(), durationMS: 20)
            case "legacy":
                return CommandOutput(exitCode: 1, stdout: legacyShapesJSON, stderr: Data(), durationMS: 20)
            default:
                return CommandOutput(exitCode: 0, stdout: filteredCleanJSON, stderr: Data(), durationMS: 20)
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

        // 1. Incomplete scan with 0 findings MUST have ok == false (#2) and decode unscanned_formulae map (#15).
        let incomplete = try await service.vulnsSummary()
        #expect(!incomplete.complete)
        #expect(!incomplete.ok)
        #expect(incomplete.unscannedFormulae == ["alpha-tool", "zeta-tool"])
        #expect(incomplete.unscannedFormulaeReasons == ["alpha-tool": "head build", "zeta-tool": "missing sbom"])
        let cachedAfterIncomplete = try #require(try service.cachedDiagnosticSnapshot(for: .brewVulns))
        #expect(!cachedAfterIncomplete.ok)

        // 2. Filtered call must NOT overwrite global snapshot or publish .diagnosticsUpdated (#5).
        let filtered = try await service.vulnsSummary(severity: "critical", fixAvailableOnly: true)
        #expect(filtered.ok)
        #expect(filtered.checked == 1)
        let cachedStillIncomplete = try #require(try service.cachedDiagnosticSnapshot(for: .brewVulns))
        #expect(!cachedStillIncomplete.ok)
        let decodedCached = try ActionPlan.makeJSONDecoder().decode(
            BrewVulnsReport.self,
            from: Data(cachedStillIncomplete.payloadJSON.utf8)
        )
        #expect(decodedCached.checked == 10)
        #expect(decodedCached.unscannedFormulaeReasons["alpha-tool"] == "head build")

        // 3. Legacy array shapes for patched & unscanned_formulae still decode cleanly (#1, #15).
        modeLock.withLock { $0 = "legacy" }
        let legacy = try await service.vulnsSummary()
        #expect(legacy.findings.first?.patched == ["CVE-2025-00001"])
        #expect(legacy.unscannedFormulae == ["legacy-unscanned"])

        // 4. Complete scan with 0 findings reports ok == true.
        modeLock.withLock { $0 = "clean" }
        let clean = try await service.vulnsSummary()
        #expect(clean.ok)

        let events = await drainBrewEvents(from: stream, finishing: eventBus)
        #expect(
            events == [
                .diagnosticsUpdated(source: .brewVulns, ok: false, timestamp: fixedNow),
                .diagnosticsUpdated(source: .brewVulns, ok: false, timestamp: fixedNow),
                .diagnosticsUpdated(source: .brewVulns, ok: true, timestamp: fixedNow),
            ]
        )
    }

    @Test("BrewDoctorTier decodes numeric tiers, numeric strings, and unsupported string")
    func brewDoctorUnsupportedTierDecoding() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-doctor-tier")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let doctorJSON = Data(
            """
            {
              "tier": "unsupported",
              "findings": [
                {"check": "check_os", "tier": "unsupported", "text": "Unsupported macOS version"},
                {"check": "check_clt", "tier": "2", "text": "CLT needs update"}
              ]
            }
            """.utf8
        )
        let runner = BrewStubCommandRunner { _ in
            CommandOutput(exitCode: 1, stdout: doctorJSON, stderr: Data(), durationMS: 25)
        }
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore
        )

        let report = try await service.doctorReport()
        #expect(!report.ok)
        #expect(report.tier == .unsupported)
        #expect(report.findings.count == 2)
        #expect(report.findings[0].tier == .unsupported)
        #expect(report.findings[1].tier == .numeric(2))

        // ExpressibleByIntegerLiteral & Codable round-trip + invalid string rejection.
        let literalTier: BrewDoctorTier = 1
        #expect(literalTier == .numeric(1))
        let encoder = ActionPlan.makeJSONEncoder()
        let decoder = ActionPlan.makeJSONDecoder()
        #expect(
            try decoder.decode(BrewDoctorTier.self, from: encoder.encode(BrewDoctorTier.unsupported)) == .unsupported)
        #expect(try decoder.decode(BrewDoctorTier.self, from: encoder.encode(literalTier)) == .numeric(1))
        #expect(throws: (any Error).self) {
            _ = try decoder.decode(BrewDoctorTier.self, from: Data("\"bogus\"".utf8))
        }
    }

    @Test(
        "syncCatalog serializes concurrent mirror switches, clears omitted 200 ETag, and preserves healthy mirror on override error"
    )
    func syncCatalogSerializationETagClearAndFailurePreservation() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-sync-serial")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        let caskFixture = try loadBrewFixtureData(named: "cask.json")
        let formulaFixture = try loadBrewFixtureData(named: "formula.json")

        actor MirrorGate {
            private var mirrorACaskEntered = false
            private var enterWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            private var released = false

            func markMirrorACaskStarted() async {
                mirrorACaskEntered = true
                enterWaiter?.resume()
                enterWaiter = nil
                if !released {
                    await withCheckedContinuation { cont in
                        releaseWaiter = cont
                    }
                }
            }

            func waitForMirrorACask() async {
                if mirrorACaskEntered { return }
                await withCheckedContinuation { cont in
                    enterWaiter = cont
                }
            }

            func releaseMirrorA() {
                released = true
                releaseWaiter?.resume()
                releaseWaiter = nil
            }
        }

        let gate = MirrorGate()
        let fetcher = BrewStubHTTPFetcher { call, destination async throws(RackError) in
            let urlString = call.url.absoluteString
            if urlString == "https://mirror-a.example/api/cask.json" {
                await gate.markMirrorACaskStarted()
                try writeDownloadPayload(caskFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination, statusCode: 200, etag: "\"a-cask\"", bytesWritten: Int64(caskFixture.count))
            }
            if urlString == "https://mirror-a.example/api/formula.json" {
                try writeDownloadPayload(formulaFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: "\"a-formula\"",
                    bytesWritten: Int64(formulaFixture.count)
                )
            }
            if urlString == "https://mirror-b.example/api/cask.json" {
                try writeDownloadPayload(caskFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination, statusCode: 200, etag: "\"b-cask\"", bytesWritten: Int64(caskFixture.count))
            }
            if urlString == "https://mirror-b.example/api/formula.json" {
                try writeDownloadPayload(formulaFixture, to: destination)
                return HTTPDownloadResult(
                    fileURL: destination,
                    statusCode: 200,
                    etag: nil,  // Omit ETag on 200 to verify stale ETag is cleared (#11).
                    bytesWritten: Int64(formulaFixture.count)
                )
            }
            throw .networkError(detail: "Mirror C unreachable")
        }

        let service = BrewService(
            paths: paths,
            commandRunner: BrewStubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: fetcher,
            catalogStore: catalogStore,
            stateStore: stateStore
        )

        // Start mirror A sync and hold it mid-flight at cask.json, then launch mirror B concurrently (#4, #10).
        let taskA = Task {
            try await service.syncCatalog(force: true, apiDomainOverride: "https://mirror-a.example/api")
        }
        await gate.waitForMirrorACask()

        let taskB = Task {
            try await service.syncCatalog(force: true, apiDomainOverride: "https://mirror-b.example/api")
        }
        // Yield briefly so taskB queues on the FIFO serializer, then release mirror A.
        await Task.yield()
        await gate.releaseMirrorA()

        let reportA = try await taskA.value
        let reportB = try await taskB.value
        #expect(reportA.apiDomain == "https://mirror-a.example/api")
        #expect(reportB.apiDomain == "https://mirror-b.example/api")

        // Verify zero interleaving: mirror-a finishes both endpoints before mirror-b begins.
        let orderedURLs = fetcher.downloadCalls.map(\.url.absoluteString)
        #expect(
            orderedURLs == [
                "https://mirror-a.example/api/cask.json",
                "https://mirror-a.example/api/formula.json",
                "https://mirror-b.example/api/cask.json",
                "https://mirror-b.example/api/formula.json",
            ]
        )

        // Verify 200 response omitting ETag clears stored ETag (#11).
        let formulaState = try #require(try catalogStore.syncState(for: .brewFormula))
        #expect(formulaState.endpointURL == "https://mirror-b.example/api/formula.json")
        #expect(formulaState.etag == nil)

        // Failing override (mirror-c) must preserve prior healthy mirror-b endpoint & ETag (#10).
        await #expect(throws: RackError.self) {
            _ = try await service.syncCatalog(force: true, apiDomainOverride: "https://mirror-c.example/api")
        }
        let caskStateAfterFail = try #require(try catalogStore.syncState(for: .brewCask))
        #expect(caskStateAfterFail.endpointURL == "https://mirror-b.example/api/cask.json")
        #expect(caskStateAfterFail.etag == "\"b-cask\"")
        #expect(caskStateAfterFail.lastOKAt != nil)
        #expect(caskStateAfterFail.lastError != nil)
    }

    @Test("execute surfaces post-mutation inventory refresh failure without hiding exit-0 mutation")
    func mutationSuccessWithInventoryRefreshFailure() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-inv-fail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["info", "--installed", "--json=v2"] {
                throw .commandFailed(command: "brew info", exitCode: 1, stderrSummary: "inventory read error")
            }
            return CommandOutput(exitCode: 0, stdout: Data("Installed\n".utf8), stderr: Data(), durationMS: 50)
        }
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus)
        )

        let plan = BrewMutationPlan(
            action: .install,
            kind: .cask,
            target: "coteditor",
            arguments: ["install", "--cask", "coteditor"]
        )
        let result = try await service.execute(plan: plan)
        #expect(result.exitCode == 0)
        #expect(!result.wasCancelled)
        #expect(!result.inventoryRefreshSucceeded)
        #expect(result.inventoryRefreshError != nil)
        #expect(result.caskInventoryEvent == nil)

        let events = await drainBrewEvents(from: stream, finishing: eventBus)
        let sawCaskEvent = events.contains { event in
            if case .caskInventoryChanged = event { return true }
            return false
        }
        #expect(!sawCaskEvent)
    }

    @Test("Streaming JSON framer handles UTF-8 BOM split across 1-byte and 2-byte chunk boundaries")
    func streamingUTF8BOMAcrossTinyChunks() throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-bom")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bomEmptyURL = tempDir.appendingPathComponent("bom-empty.json")
        var bomEmpty = Data([0xEF, 0xBB, 0xBF])
        bomEmpty.append(Data("[]".utf8))
        try bomEmpty.write(to: bomEmptyURL)

        let bomOneURL = tempDir.appendingPathComponent("bom-one.json")
        var bomOne = Data([0xEF, 0xBB, 0xBF])
        bomOne.append(Data(#"[{"name":"jq"}]"#.utf8))
        try bomOne.write(to: bomOneURL)

        let plainEmptyURL = tempDir.appendingPathComponent("plain-empty.json")
        try Data("[]".utf8).write(to: plainEmptyURL)

        for chunkSize in [1, 2] {
            var emptyCount = 0
            try BrewService.streamTopLevelJSONObjects(from: bomEmptyURL, source: "bom-empty", chunkSize: chunkSize) {
                _ in emptyCount += 1
            }
            #expect(emptyCount == 0)

            var oneCount = 0
            try BrewService.streamTopLevelJSONObjects(from: bomOneURL, source: "bom-one", chunkSize: chunkSize) { _ in
                oneCount += 1
            }
            #expect(oneCount == 1)

            var plainCount = 0
            try BrewService.streamTopLevelJSONObjects(
                from: plainEmptyURL, source: "plain-empty", chunkSize: chunkSize
            ) { _ in plainCount += 1 }
            #expect(plainCount == 0)
        }
    }

    @Test(
        "brew.env follows Homebrew presence-flag semantics and serializes concurrent BrewService and ProxySyncService writes"
    )
    func brewEnvPresenceSemanticsAndConcurrentWriters() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-env-race")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        // 1. Presence semantics (#14): "0" and "false" are non-empty so Homebrew treats them as enabled.
        try BrewEnvPatcher.apply(
            updates: [
                "HOMEBREW_NO_ENV_HINTS": "0",
                "HOMEBREW_NO_ASK": "false",
                "HOMEBREW_NO_AUTO_UPDATE": "0",
            ],
            to: paths.authoritativeBrewEnvURL
        )
        let runner = BrewStubCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let brewService = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            stateStore: stateStore
        )
        let readFlags = try brewService.readBrewEnvSettings()
        #expect(readFlags.noEnvHints)
        #expect(readFlags.noAsk)
        #expect(readFlags.noAutoUpdate)

        // 2. Concurrent BrewService + ProxySyncService patches on the same brew.env never lose updates (#8).
        let proxyService = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<12 {
                group.addTask {
                    _ = try brewService.updateBrewEnvSettings(["CUSTOM_CONCURRENT_\(idx)": "v\(idx)"])
                }
                group.addTask {
                    let config = ProxyConfig(
                        mode: .manual,
                        httpProxy: "http://127.0.0.1:\(7800 + idx)",
                        httpsProxy: "http://127.0.0.1:\(7800 + idx)"
                    )
                    _ = try await proxyService.apply(config)
                }
            }
            try await group.waitForAll()
        }

        let finalEntries = try BrewEnvPatcher.readEntries(from: paths.authoritativeBrewEnvURL)
        for idx in 0..<12 {
            #expect(finalEntries["CUSTOM_CONCURRENT_\(idx)"] == "v\(idx)")
        }
        #expect(finalEntries["http_proxy"]?.hasPrefix("http://127.0.0.1:78") == true)
        #expect(finalEntries["https_proxy"]?.hasPrefix("http://127.0.0.1:78") == true)
    }

    @Test("plan(action: .uninstall) synthesizes non-mutating preview when --dry-run is unsupported")
    func uninstallPlanFallsBackWhenDryRunOptionUnsupported() async throws {
        let root = try makeBrewTempDir(prefix: "brew-uninstall-dryrun-fallback")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.1.0",
                appPaths: ["/Applications/CotEditor.app"]
            )
        ])

        // Case 1: `brew uninstall --dry-run` fails with invalid option, live `brew info --json=v2` succeeds.
        let liveInfoJSON = Data(
            """
            {
              "formulae": [],
              "casks": [{
                "token": "coteditor",
                "full_token": "coteditor",
                "name": ["CotEditor"],
                "desc": "Plain-text editor",
                "homepage": "https://coteditor.com",
                "version": "5.1.0",
                "installed": "5.1.0",
                "outdated": false,
                "tap": "homebrew/cask",
                "artifacts": [{"app": ["CotEditor.app"]}]
              }]
            }
            """.utf8
        )
        let liveRunner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments.contains("uninstall") && spec.arguments.contains("--dry-run") {
                throw .commandFailed(
                    command: "brew uninstall --dry-run --cask coteditor",
                    exitCode: 1,
                    stderrSummary: "Error: invalid option: --dry-run"
                )
            }
            if spec.arguments.first == "info" {
                return CommandOutput(exitCode: 0, stdout: liveInfoJSON, stderr: Data(), durationMS: 5)
            }
            throw .commandFailed(command: "unexpected", exitCode: 1, stderrSummary: "Must never invoke real uninstall")
        }
        let liveService = BrewService(
            paths: paths,
            commandRunner: liveRunner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        let livePlan = try await liveService.plan(action: .uninstall, kind: .cask, target: "coteditor")
        #expect(livePlan.affectedPackages == ["coteditor"])
        #expect(livePlan.dryRunOutput.contains("does not support `brew uninstall --dry-run`"))
        #expect(livePlan.dryRunOutput.contains("5.1.0"))
        #expect(livePlan.dryRunOutput.contains("CotEditor.app"))
        #expect(livePlan.dryRunOutput.contains("homebrew/cask"))
        #expect(
            !liveRunner.recordedSpecs.contains {
                $0.arguments.contains("uninstall") && !$0.arguments.contains("--dry-run")
            }
        )

        // Case 2: Both `--dry-run` is unsupported AND `brew info` fails -> falls back to cached installed record.
        let cachedRunner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments.contains("uninstall") && spec.arguments.contains("--dry-run") {
                throw .commandFailed(
                    command: "brew uninstall --dry-run --cask coteditor",
                    exitCode: 1,
                    stderrSummary: "Error: unknown option: --dry-run"
                )
            }
            throw .networkError(detail: "offline")
        }
        let cachedService = BrewService(
            paths: paths,
            commandRunner: cachedRunner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        let cachedPlan = try await cachedService.plan(action: .uninstall, kind: .cask, target: "coteditor")
        #expect(cachedPlan.affectedPackages == ["coteditor"])
        #expect(cachedPlan.dryRunOutput.contains("5.1.0"))
        #expect(cachedPlan.dryRunOutput.contains("/Applications/CotEditor.app"))

        // Case 3: Genuine uninstall failure (not an unsupported option) is rethrown untouched.
        let failingRunner = BrewStubCommandRunner { _ throws(RackError) in
            throw .commandFailed(
                command: "brew uninstall --dry-run jq",
                exitCode: 1,
                stderrSummary: "Error: No such keg: /opt/homebrew/Cellar/jq"
            )
        }
        let failingService = BrewService(
            paths: paths,
            commandRunner: failingRunner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )
        await #expect(throws: RackError.self) {
            _ = try await failingService.plan(action: .uninstall, kind: .formula, target: "jq")
        }
    }

    // MARK: - Phase 6 Symmetry: Zero-Subprocess Metadata, Uses, Batch Upgrades, Reinstall, Pin & Maintenance

    @Test("Parses --json=v2 metadata into inventory, search, and detail without extra subprocesses")
    func zeroSubprocessJSONv2MetadataParsing() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-phase6-meta")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let fixedNow = Date(timeIntervalSince1970: 1_765_700_000)

        let infoJSON = """
            {
              "formulae": [
                {
                  "name": "postgresql@17",
                  "full_name": "postgresql@17",
                  "tap": "homebrew/core",
                  "desc": "Object-relational database system",
                  "homepage": "https://www.postgresql.org/",
                  "versions": { "stable": "17.4" },
                  "dependencies": ["openssl@3"],
                  "installed": [{ "version": "17.4", "installed_on_request": true }],
                  "linked_keg": null,
                  "keg_only": true,
                  "pinned": true,
                  "pinned_version": "17.4",
                  "service": { "name": { "macos": "homebrew.mxcl.postgresql@17" } },
                  "outdated": false,
                  "deprecated": false,
                  "disabled": false
                },
                {
                  "name": "oniguruma",
                  "full_name": "oniguruma",
                  "tap": "homebrew/core",
                  "desc": "Regular expressions library",
                  "versions": { "stable": "6.9.10" },
                  "installed": [{ "version": "6.9.10", "installed_on_request": false }],
                  "keg_only": false,
                  "pinned": false,
                  "service": null,
                  "outdated": false,
                  "deprecated": true,
                  "disabled": false
                }
              ],
              "casks": [
                {
                  "token": "ghostty",
                  "full_token": "ghostty",
                  "tap": "homebrew/cask",
                  "name": ["Ghostty"],
                  "desc": "Terminal emulator",
                  "homepage": "https://ghostty.org/",
                  "version": "1.2.0",
                  "installed": "1.1.3",
                  "outdated": true,
                  "pinned": true,
                  "pinned_version": "1.1.3",
                  "auto_updates": true,
                  "artifacts": [{ "app": ["Ghostty.app"] }],
                  "deprecated": false,
                  "disabled": false
                }
              ]
            }
            """

        try catalogStore.replaceBrewCatalog(
            kind: .formula,
            records: [
                BrewCatalogRecord(kind: .formula, token: "postgresql@17", desc: "Object-relational database system"),
                BrewCatalogRecord(
                    kind: .formula, token: "oniguruma", desc: "Regular expressions library", deprecated: true),
            ]
        )
        try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: [
                BrewCatalogRecord(kind: .cask, token: "ghostty", displayName: "Ghostty", desc: "Terminal emulator")
            ]
        )

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["info", "--installed", "--json=v2"]
                || spec.arguments == ["info", "--formula", "postgresql@17", "--json=v2"]
                || spec.arguments == ["info", "--cask", "ghostty", "--json=v2"]
            {
                return CommandOutput(exitCode: 0, stdout: Data(infoJSON.utf8), stderr: Data(), durationMS: 12)
            }
            throw .commandFailed(command: "unexpected", exitCode: 1, stderrSummary: "unexpected")
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            nowProvider: { fixedNow }
        )

        let records = try await service.refreshInstalledInventory()
        #expect(records.count == 3)

        let pgRecord = try #require(records.first { $0.token == "postgresql@17" })
        #expect(pgRecord.pinned)
        #expect(pgRecord.pinnedVersion == "17.4")
        #expect(pgRecord.installedOnRequest == true)
        #expect(pgRecord.hasService)
        #expect(pgRecord.kegOnly)
        #expect(!pgRecord.autoUpdates)

        let depRecord = try #require(records.first { $0.token == "oniguruma" })
        #expect(depRecord.installedOnRequest == false)
        #expect(!depRecord.hasService)
        #expect(!depRecord.pinned)

        let caskRecord = try #require(records.first { $0.token == "ghostty" })
        #expect(caskRecord.pinned)
        #expect(caskRecord.pinnedVersion == "1.1.3")
        #expect(caskRecord.autoUpdates)
        #expect(caskRecord.installedOnRequest == nil)

        // Verify metadata propagates through CatalogStore search & listInstalledWithCatalogMetadata.
        let searchPG = try #require(service.search(query: "postgresql@17").first)
        #expect(searchPG.pinned)
        #expect(searchPG.hasService)
        #expect(searchPG.kegOnly)
        #expect(searchPG.installedOnRequest == true)

        let installedList = try catalogStore.listInstalledWithCatalogMetadata()
        let listedCask = try #require(installedList.first { $0.record.token == "ghostty" })
        #expect(listedCask.pinned)
        #expect(listedCask.pinnedVersion == "1.1.3")
        #expect(listedCask.autoUpdates)

        // Verify detail() carries all new fields.
        let pgDetail = try await service.detail(token: "postgresql@17", kind: .formula)
        #expect(pgDetail.pinned)
        #expect(pgDetail.pinnedVersion == "17.4")
        #expect(pgDetail.hasService)
        #expect(pgDetail.kegOnly)
        #expect(pgDetail.installedOnRequest == true)

        let caskDetail = try await service.detail(token: "ghostty", kind: .cask)
        #expect(caskDetail.pinned)
        #expect(caskDetail.autoUpdates)
    }

    @Test(
        "usesInstalled, planUpgradeAll, planUpgradeVulnerable, planReinstall (no --dry-run), pin/unpin, and maintenance"
    )
    func phase6BrewSymmetryOperations() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-phase6-ops")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let eventStream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_710_000)

        try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: [
                BrewCatalogRecord(
                    kind: .cask,
                    token: "zoom",
                    displayName: "Zoom",
                    desc: "Video conferencing",
                    hasPkgArtifact: true
                )
            ]
        )
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "zoom",
                tap: "homebrew/cask",
                installedVersion: "6.0.0",
                outdated: true,
                appPaths: ["/Applications/zoom.us.app"],
                updatedAt: fixedNow
            )
        ])

        let zoomInfoJSON = """
            {
              "formulae": [],
              "casks": [
                {
                  "token": "zoom",
                  "full_token": "zoom",
                  "tap": "homebrew/cask",
                  "name": ["Zoom"],
                  "desc": "Video communication platform",
                  "homepage": "https://www.zoom.us/",
                  "version": "7.2.5.90525",
                  "installed": "6.0.0",
                  "outdated": true,
                  "artifacts": [{ "pkg": ["zoomusInstallerFull.pkg"] }]
                }
              ]
            }
            """
        let infoFixture = try loadBrewFixtureData(named: "brew_info_installed.json")
        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["uses", "--installed", "oniguruma"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("ripgrep\njq\njq\n".utf8),
                    stderr: Data(),
                    durationMS: 10
                )
            }
            if spec.arguments == ["upgrade", "--dry-run"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data(
                        "==> Would upgrade 2 outdated packages:\nuv 0.13.14 -> 0.13.15\nzoom 6.0.0 -> 7.2.5\n".utf8),
                    stderr: Data(),
                    durationMS: 15
                )
            }
            if spec.arguments == ["upgrade", "--vulnerable", "--dry-run", "--severity=high"]
                || spec.arguments == ["upgrade", "--vulnerable", "--dry-run", "--severity=medium"]
            {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("==> Would upgrade 1 vulnerable package:\nopenssl@3 3.4.0 -> 3.4.1\n".utf8),
                    stderr: Data(),
                    durationMS: 15
                )
            }
            if spec.arguments == ["info", "--installed", "--json=v2"]
                || spec.arguments == ["info", "--formula", "jq", "--json=v2"]
            {
                return CommandOutput(exitCode: 0, stdout: infoFixture, stderr: Data(), durationMS: 12)
            }
            if spec.arguments == ["info", "--cask", "zoom", "--json=v2"] {
                return CommandOutput(exitCode: 0, stdout: Data(zoomInfoJSON.utf8), stderr: Data(), durationMS: 12)
            }
            if spec.arguments == ["pin", "--formula", "jq"]
                || spec.arguments == ["unpin", "--formula", "jq"]
                || spec.arguments == ["pin", "--cask", "zoom"]
                || spec.arguments == ["unpin", "--cask", "zoom"]
            {
                return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 8)
            }
            if spec.arguments == ["cleanup", "-n"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data(
                        "Would remove: ~/Library/Caches/Homebrew/jq--1.8.1.bottle.tar.gz (1.2MB)\nWould remove: /opt/homebrew/Cellar/jq/1.8.1 (3.4MB)\n"
                            .utf8
                    ),
                    stderr: Data(),
                    durationMS: 10
                )
            }
            if spec.arguments == ["cleanup", "-n", "-s"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("Would remove: ~/Library/Caches/Homebrew/downloads/abc.dmg\n".utf8),
                    stderr: Data(),
                    durationMS: 10
                )
            }
            if spec.arguments == ["autoremove", "-n"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("==> Would autoremove 2 unneeded formulae:\nlibyaml\nmpdecimal\n".utf8),
                    stderr: Data(),
                    durationMS: 10
                )
            }
            if spec.arguments == ["autoremove"] || spec.arguments == ["cleanup"] || spec.arguments == ["cleanup", "-s"]
            {
                return CommandOutput(exitCode: 0, stdout: Data("Cleaned.\n".utf8), stderr: Data(), durationMS: 15)
            }
            if spec.arguments == ["reinstall", "--formula", "jq"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("Reinstalled jq.\n".utf8), stderr: Data(), durationMS: 15)
            }
            throw .commandFailed(
                command: "brew \(spec.arguments.joined(separator: " "))",
                exitCode: 1,
                stderrSummary: "unexpected command"
            )
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            writabilityChecker: { _ in true },
            nowProvider: { fixedNow }
        )

        // 1. usesInstalled deduplicates and sorts dependents.
        let dependents = try await service.usesInstalled(formula: "oniguruma")
        #expect(dependents == ["jq", "ripgrep"])

        // 2. planUpgradeAll detects outdated .pkg cask elevation and dry-run affected list.
        let upgradeAllPlan = try await service.planUpgradeAll()
        #expect(upgradeAllPlan.action == .upgradeAll)
        #expect(upgradeAllPlan.arguments == ["upgrade"])
        #expect(upgradeAllPlan.requiresElevation)
        #expect(upgradeAllPlan.elevationReasons.contains("cask_pkg_artifact"))
        #expect(upgradeAllPlan.affectedPackages == ["uv", "zoom"])

        // 3. planUpgradeVulnerable validates Homebrew 7.0.21 severity (`low|medium|high|critical`) and rejects `moderate`.
        let vulnPlan = try await service.planUpgradeVulnerable(minSeverity: "HIGH")
        #expect(vulnPlan.action == .upgradeVulnerable)
        #expect(vulnPlan.arguments == ["upgrade", "--vulnerable", "--severity=high"])
        #expect(vulnPlan.affectedPackages == ["openssl@3"])
        let mediumPlan = try await service.planUpgradeVulnerable(minSeverity: "medium")
        #expect(mediumPlan.arguments == ["upgrade", "--vulnerable", "--severity=medium"])
        await #expect(throws: RackError.self) {
            _ = try await service.planUpgradeVulnerable(minSeverity: "moderate")
        }
        await #expect(throws: RackError.self) {
            _ = try await service.planUpgradeVulnerable(minSeverity: "invalid_sev")
        }

        // 4. planReinstall NEVER passes --dry-run (formula & cask + plan() routing).
        let formulaReinstall = try await service.plan(action: .reinstall, kind: .formula, target: "jq")
        #expect(formulaReinstall.action == .reinstall)
        #expect(formulaReinstall.arguments == ["reinstall", "--formula", "jq"])
        #expect(!formulaReinstall.requiresElevation)
        #expect(formulaReinstall.dryRunOutput.contains("brew reinstall --formula jq"))

        let caskReinstall = try await service.planReinstall(target: "zoom", kind: .cask)
        #expect(caskReinstall.arguments == ["reinstall", "--cask", "zoom"])
        #expect(caskReinstall.requiresElevation)
        #expect(caskReinstall.elevationReasons.contains("cask_pkg_artifact"))
        #expect(
            !runner.recordedSpecs.contains { $0.arguments.contains("reinstall") && $0.arguments.contains("--dry-run") })

        // Execute upgradeAll via interactive runner first (capturing zoom 6.0.0 -> 7.2.5.90525 CaskInventoryChanged),
        // then formula reinstall non-interactively.
        let interactiveRunner = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 25)
        }
        let upgradeAllResult = try await service.execute(plan: upgradeAllPlan, interactiveRunner: interactiveRunner)
        #expect(upgradeAllResult.usedInteractiveRunner)
        #expect(upgradeAllResult.caskInventoryEvent?.upgradedTokens == ["zoom"])
        #expect(interactiveRunner.recordedSpecs.first?.arguments == ["upgrade"])

        let reinstallResult = try await service.execute(plan: formulaReinstall)
        #expect(reinstallResult.exitCode == 0)
        #expect(!reinstallResult.wasCancelled)

        // 5. pin & unpin support both --formula and --cask on Homebrew 7.0.21 and return refresh outcomes.
        let pinFormulaRes = try await service.pin(target: "jq", kind: .formula)
        #expect(pinFormulaRes.pinned && pinFormulaRes.inventoryRefreshSucceeded)
        let unpinFormulaRes = try await service.unpin(target: "jq", kind: .formula)
        #expect(!unpinFormulaRes.pinned && unpinFormulaRes.inventoryRefreshSucceeded)
        let pinCaskRes = try await service.pin(target: "zoom", kind: .cask)
        #expect(pinCaskRes.pinned && pinCaskRes.inventoryRefreshSucceeded)
        let unpinCaskRes = try await service.unpin(target: "zoom", kind: .cask)
        #expect(!unpinCaskRes.pinned && unpinCaskRes.inventoryRefreshSucceeded)
        #expect(runner.recordedSpecs.contains { $0.arguments == ["pin", "--formula", "jq"] })
        #expect(runner.recordedSpecs.contains { $0.arguments == ["unpin", "--cask", "zoom"] })

        // 6. previewMaintenance & runMaintenance respect safe default (scrub = false) and set HOMEBREW_NO_AUTOREMOVE=1 on cleanup.
        let safePreview = try await service.previewMaintenance()
        #expect(!safePreview.scrubEnabled)
        #expect(safePreview.cleanupEntries.count == 2)
        #expect(safePreview.autoremovePackages == ["libyaml", "mpdecimal"])
        #expect(safePreview.hasActionableCleanup)
        #expect(safePreview.hasActionableAutoremove)
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["cleanup", "-n"] && $0.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1"
            }
        )

        let scrubPreview = try await service.previewMaintenance(scrub: true)
        #expect(scrubPreview.scrubEnabled)
        #expect(scrubPreview.cleanupEntries.count == 1)
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["cleanup", "-n", "-s"] && $0.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1"
            }
        )

        let noopResult = try await service.runMaintenance(cleanup: false, autoremove: false)
        #expect(!noopResult.ranCleanup && !noopResult.ranAutoremove)

        let maintResult = try await service.runMaintenance(cleanup: true, autoremove: true, scrub: false)
        #expect(maintResult.ranCleanup)
        #expect(maintResult.ranAutoremove)
        #expect(!maintResult.wasCancelled)
        #expect(maintResult.inventoryRefreshSucceeded)
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["cleanup"] && $0.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1"
            }
        )
        #expect(
            runner.recordedSpecs.contains {
                $0.arguments == ["autoremove"] && $0.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == nil
            }
        )
        #expect(!runner.recordedSpecs.contains { $0.arguments == ["cleanup", "-s"] })

        // Interactive maintenance cancellation reconciles inventory before returning and skips cleanup.
        let infoCountBeforeCancel =
            runner.recordedSpecs.filter { $0.arguments == ["info", "--installed", "--json=v2"] }.count
        let cancellingInteractive = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 130, wasCancelled: true, durationMS: 5)
        }
        let cancelledMaint = try await service.runMaintenance(
            cleanup: true,
            autoremove: true,
            interactiveRunner: cancellingInteractive
        )
        #expect(cancelledMaint.wasCancelled)
        #expect(!cancelledMaint.ranCleanup)
        let infoCountAfterCancel =
            runner.recordedSpecs.filter { $0.arguments == ["info", "--installed", "--json=v2"] }.count
        #expect(infoCountAfterCancel == infoCountBeforeCancel + 1)

        // Cancelled & failed execute(plan:) also reconcile partial inventory changes while preserving outcome.
        let infoCountBeforeExecCancel = infoCountAfterCancel
        let cancelledUpgrade = try await service.execute(plan: upgradeAllPlan, interactiveRunner: cancellingInteractive)
        #expect(cancelledUpgrade.wasCancelled)
        #expect(
            runner.recordedSpecs.filter { $0.arguments == ["info", "--installed", "--json=v2"] }.count
                == infoCountBeforeExecCancel + 1
        )

        let failingInteractive = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 1, wasCancelled: false, durationMS: 5)
        }
        await #expect(throws: RackError.self) {
            _ = try await service.execute(plan: upgradeAllPlan, interactiveRunner: failingInteractive)
        }
        #expect(
            runner.recordedSpecs.filter { $0.arguments == ["info", "--installed", "--json=v2"] }.count
                == infoCountBeforeExecCancel + 2
        )

        let events = await drainBrewEvents(from: eventStream, finishing: eventBus)
        #expect(
            events.contains {
                if case .brewInventoryChanged = $0 { return true }
                return false
            })
    }

    @Test("pin and runMaintenance report post-mutation inventory refresh failure separately")
    func pinAndMaintenanceReportRefreshFailureSeparately() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-refresh-partial")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let eventBus = RackEventBus()

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["pin", "--formula", "jq"] || spec.arguments == ["autoremove"] {
                return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["info", "--installed", "--json=v2"] {
                throw .commandFailed(
                    command: "brew info --installed --json=v2",
                    exitCode: 1,
                    stderrSummary: "simulated inventory read failure"
                )
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }

        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            engineCoordinator: EngineCoordinator(eventBus: eventBus),
            writabilityChecker: { _ in true }
        )

        let pinRes = try await service.pin(target: "jq", kind: .formula)
        #expect(pinRes.pinned)
        #expect(!pinRes.inventoryRefreshSucceeded)
        #expect(pinRes.inventoryRefreshError != nil)

        let maintRes = try await service.runMaintenance(cleanup: false, autoremove: true)
        #expect(maintRes.ranAutoremove)
        #expect(!maintRes.inventoryRefreshSucceeded)
        #expect(maintRes.inventoryRefreshError != nil)
    }

    @Test("brew uninstall always injects HOMEBREW_NO_AUTOREMOVE=1 and never passes --yes")
    func brewUninstallSafetyAndAutoremoveGuard() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-uninstall-safety")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let runner = BrewStubCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        let formulaPlan = try await service.plan(action: .uninstall, kind: .formula, target: "jq")
        #expect(!formulaPlan.arguments.contains("--yes"))
        #expect(!formulaPlan.arguments.contains("-y"))

        _ = try await service.execute(plan: formulaPlan)

        let caskPlan = try await service.plan(action: .uninstall, kind: .cask, target: "coteditor")
        #expect(!caskPlan.arguments.contains("--yes"))
        let interactiveRunner = BrewStubInteractiveRunner { _ in
            InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 5)
        }
        _ = try await service.execute(plan: caskPlan, interactiveRunner: interactiveRunner)

        let uninstallPipeSpecs = runner.recordedSpecs.filter { $0.arguments.first == "uninstall" }
        #expect(uninstallPipeSpecs.count >= 3)
        for spec in uninstallPipeSpecs {
            #expect(!spec.arguments.contains("--yes") && !spec.arguments.contains("-y"))
            #expect(spec.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1")
        }
        let uninstallPTYSpecs = interactiveRunner.recordedSpecs.filter { $0.arguments.first == "uninstall" }
        #expect(uninstallPTYSpecs.count == 1)
        #expect(!uninstallPTYSpecs[0].arguments.contains("--yes") && !uninstallPTYSpecs[0].arguments.contains("-y"))
        #expect(uninstallPTYSpecs[0].environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1")

        let forgedPlan = BrewMutationPlan(
            action: .uninstall,
            kind: .formula,
            target: "jq",
            arguments: ["uninstall", "--yes", "jq"]
        )
        await #expect(throws: RackError.self) {
            _ = try await service.execute(plan: forgedPlan)
        }
    }

    @Test("ADR-5 Option 1 blocks in-place cmdrack cask self-upgrade and skips it in planUpgradeAll")
    func selfUpgradeGuardAndUpgradeAllSkip() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-self-upgrade")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "cmdrack",
                tap: "liusxml/cmdrack",
                installedVersion: "0.1.0",
                outdated: true,
                appPaths: ["/Applications/CmdRack.app"]
            )
        ])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/self_upgrade_brew_outdated.txt")
        let mixedDryRun = try Data(contentsOf: fixtureURL)
        let modeBox = OSAllocatedUnfairLock(initialState: "mixed")

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["upgrade", "--dry-run"] {
                let mode = modeBox.withLock { $0 }
                let stdout =
                    mode == "mixed"
                    ? mixedDryRun
                    : Data("==> Would upgrade 1 outdated package:\ncmdrack 0.1.0 -> 0.2.0\n".utf8)
                return CommandOutput(exitCode: 0, stdout: stdout, stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["upgrade", "uv", "zoom"] {
                return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
            }
            if spec.arguments == ["info", "--installed", "--json=v2"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8), stderr: Data(), durationMS: 5)
            }
            throw .commandFailed(
                command: "brew \(spec.arguments.joined(separator: " "))",
                exitCode: 1,
                stderrSummary: "unexpected command"
            )
        }
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        // Direct upgrade and reinstall of cmdrack cask are blocked with copyable handoff command.
        for (action, target) in [
            (BrewMutationAction.upgrade, "cmdrack"),
            (BrewMutationAction.upgrade, "homebrew/cask/cmdrack"),
            (BrewMutationAction.reinstall, "cmdrack"),
        ] {
            do {
                _ = try await service.plan(action: action, kind: .cask, target: target)
                Issue.record("Expected self-upgrade guard to block \(action.rawValue) --cask \(target)")
            } catch {
                #expect(BrewService.isSelfUpgradeBlockedError(error))
            }
        }

        let directPlan = BrewMutationPlan(
            action: .upgrade,
            kind: .cask,
            target: "cmdrack",
            arguments: ["upgrade", "--cask", "cmdrack"]
        )
        do {
            _ = try await service.execute(plan: directPlan)
            Issue.record("Expected execute() to block direct cmdrack self-upgrade")
        } catch {
            #expect(BrewService.isSelfUpgradeBlockedError(error))
        }

        // planUpgradeAll excludes cmdrack when other packages are outdated.
        let mixedPlan = try await service.planUpgradeAll()
        #expect(mixedPlan.arguments == ["upgrade", "uv", "zoom"])
        #expect(mixedPlan.affectedPackages == ["uv", "zoom"])
        #expect(mixedPlan.skippedSelfUpgradeCommand == BrewService.selfUpgradeTerminalCommand)
        #expect(mixedPlan.dryRunOutput.contains(BrewService.selfUpgradeTerminalCommand))
        let mixedExec = try await service.execute(plan: mixedPlan)
        #expect(mixedExec.exitCode == 0)

        // When cmdrack is the only outdated package, planUpgradeAll returns a safe no-op plan.
        modeBox.withLock { $0 = "only_self" }
        let onlySelfPlan = try await service.planUpgradeAll()
        #expect(onlySelfPlan.arguments.isEmpty)
        #expect(onlySelfPlan.affectedPackages.isEmpty)
        #expect(onlySelfPlan.skippedSelfUpgradeCommand == BrewService.selfUpgradeTerminalCommand)
        let beforeCount = runner.recordedSpecs.count
        let noopExec = try await service.execute(plan: onlySelfPlan)
        #expect(noopExec.exitCode == 0)
        #expect(runner.recordedSpecs.count == beforeCount)

        // Decode vfox uninstall ActionPlan fixture.
        let planFixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/vfox_uninstall_plan_sample.json")
        let planFixtureData = try Data(contentsOf: planFixtureURL)
        let decodedPlan = try ActionPlan.makeJSONDecoder().decode(ActionPlan.self, from: planFixtureData)
        #expect(decodedPlan.operations.count == 1)
        #expect(decodedPlan.operations[0].engine == .vfox)
        #expect(decodedPlan.operations[0].action == .uninstall)
        #expect(decodedPlan.operations[0].target == "nodejs")
        #expect(decodedPlan.operations[0].version == "22.14.0")
    }

    @Test("P0-11/P1-10/P3: explicit --formula, self-upgrade bare/install guards, aliases, severity & PTY env audit")
    func brewGuardAndExecutionHardening() async throws {
        let tempDir = try makeBrewTempDir(prefix: "brew-guard-hardening")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        // 1. Explicit --formula for .formula in upgrade/reinstall (while install keeps ["install", "jq"]).
        #expect(
            BrewService.mutationArguments(action: .install, kind: .formula, target: "jq", dryRun: false)
                == ["install", "jq"]
        )
        #expect(
            BrewService.mutationArguments(action: .upgrade, kind: .formula, target: "jq", dryRun: false)
                == ["upgrade", "--formula", "jq"]
        )
        #expect(
            BrewService.mutationArguments(action: .reinstall, kind: .formula, target: "jq", dryRun: false)
                == ["reinstall", "--formula", "jq"]
        )

        // 2. HOMEBREW_NO_AUTOREMOVE=1 injected for uninstall/remove/rm/cleanup aliases.
        for verb in ["uninstall", "remove", "rm", "cleanup"] {
            let env = BrewService.enforcedEnvironmentAdditions(for: [verb, "jq"], base: [:])
            #expect(env["HOMEBREW_NO_AUTOREMOVE"] == "1")
        }
        #expect(
            BrewService.enforcedEnvironmentAdditions(for: ["install", "jq"], base: [:])["HOMEBREW_NO_AUTOREMOVE"] == nil
        )

        let runner = BrewStubCommandRunner { spec throws(RackError) in
            if spec.arguments == ["info", "--installed", "--json=v2"] {
                return CommandOutput(
                    exitCode: 0, stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8), stderr: Data(), durationMS: 5
                )
            }
            if spec.arguments.first == "vulns" {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("{\"findings\":[],\"checked\":1,\"complete\":true}".utf8),
                    stderr: Data(),
                    durationMS: 5
                )
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }
        let service = BrewService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: BrewStubHTTPFetcher { _, _ throws(RackError) in throw .networkError(detail: "unused") },
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        // 3. Reject --yes / -y on forged remove/rm aliases.
        for alias in ["remove", "rm"] {
            let forged = BrewMutationPlan(
                action: .upgrade, kind: .formula, target: "jq", arguments: [alias, "--yes", "jq"]
            )
            await #expect(throws: RackError.self) {
                _ = try await service.execute(plan: forged)
            }
        }

        // 4. Fresh .install of cmdrack without --adopt is allowed before install; --adopt is blocked immediately.
        do {
            _ = try await service.plan(action: .install, kind: .cask, target: "cmdrack", adoptExistingApp: true)
            Issue.record("Expected --adopt install of cmdrack cask to be blocked")
        } catch {
            #expect(BrewService.isSelfUpgradeBlockedError(error))
        }
        let freshInstallPlan = try await service.plan(action: .install, kind: .cask, target: "cmdrack")
        #expect(freshInstallPlan.arguments == ["install", "--cask", "cmdrack"])

        // Seed outdated cmdrack cask (under custom tap) -> blocks bare ["upgrade"] and .install.
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask, token: "cmdrack", tap: "liusxml/cmdrack", installedVersion: "0.1.0", outdated: true
            )
        ])
        for blockedPlan in [
            BrewMutationPlan(action: .upgradeAll, kind: .formula, target: "all", arguments: ["upgrade"]),
            BrewMutationPlan(action: .upgradeAll, kind: .formula, target: "all", arguments: ["upgrade", "--verbose"]),
            BrewMutationPlan(
                action: .install, kind: .cask, target: "cmdrack", arguments: ["install", "--cask", "cmdrack"]),
            BrewMutationPlan(
                action: .install, kind: .cask, target: "cmdrack",
                arguments: ["install", "--cask", "--adopt", "cmdrack"], adoptExistingApp: true
            ),
        ] {
            do {
                _ = try await service.execute(plan: blockedPlan)
                Issue.record("Expected self-upgrade guard to block \(blockedPlan.arguments)")
            } catch {
                #expect(BrewService.isSelfUpgradeBlockedError(error))
            }
        }
        // Formula-only upgrade --vulnerable is NOT blocked even when cmdrack cask is outdated.
        let vulnUpgradePlan = BrewMutationPlan(
            action: .upgradeVulnerable, kind: .formula, target: "vulnerable",
            arguments: ["upgrade", "--vulnerable"]
        )
        _ = try await service.execute(plan: vulnUpgradePlan)

        // 5. vulnsSummary validates severity enum strictly before invoking brew.
        for badSeverity in ["moderate", "severe", "--evil"] {
            await #expect(throws: RackError.self) {
                _ = try await service.vulnsSummary(severity: badSeverity)
            }
        }
        let validVulns = try await service.vulnsSummary(severity: "MEDIUM")
        #expect(validVulns.ok)

        // 6. Interactive PTY Brew runs inject HOMEBREW_NO_AUTO_UPDATE=1 and enforce auditBrewEnvOverrides.
        let interactiveRunner = BrewStubInteractiveRunner { spec in
            #expect(spec.environmentAdditions["HOMEBREW_NO_AUTO_UPDATE"] == "1")
            #expect(spec.environmentAdditions["HOMEBREW_NO_AUTOREMOVE"] == "1")
            return InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 5)
        }
        let uninstallPlan = BrewMutationPlan(
            action: .uninstall, kind: .formula, target: "jq", arguments: ["uninstall", "jq"]
        )
        _ = try await service.execute(plan: uninstallPlan, interactiveRunner: interactiveRunner)
        #expect(interactiveRunner.recordedSpecs.count == 1)

        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL, withIntermediateDirectories: true
        )
        try Data("HOMEBREW_NO_AUTOREMOVE=0\n".utf8).write(to: paths.authoritativeBrewEnvURL)
        await #expect(throws: RackError.forbiddenEnvVarOverwrite(name: "HOMEBREW_NO_AUTOREMOVE")) {
            _ = try await service.execute(plan: uninstallPlan, interactiveRunner: interactiveRunner)
        }
        await #expect(throws: RackError.forbiddenEnvVarOverwrite(name: "HOMEBREW_NO_AUTOREMOVE")) {
            _ = try await service.vulnsSummary()
        }
    }
}

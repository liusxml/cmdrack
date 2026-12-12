import Foundation
import RackCore
import Testing

// MARK: - Test Harness & Isolated Fixture Helpers

private struct CLIRunResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data

    var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

private enum CLITestHarness {
    static let maxToolsListBytes = 3600
    static let maxEnvelopeBytes = ResponseBudgetEnforcer.maxResponseBytes

    static func locateCmdRackBinary() throws -> URL {
        let fileManager = FileManager.default
        var candidates: [URL] = []

        for bundle in Bundle.allBundles {
            let bundleDir = bundle.bundleURL.deletingLastPathComponent()
            candidates.append(bundleDir.appendingPathComponent("cmdrack", isDirectory: false))
        }

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // CmdRackCLITests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // Packages/CmdRackKit
        candidates.append(packageRoot.appendingPathComponent(".build/debug/cmdrack", isDirectory: false))
        candidates.append(packageRoot.appendingPathComponent(".build/out/Products/Debug/cmdrack", isDirectory: false))
        candidates.append(
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/cmdrack", isDirectory: false)
        )

        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate.path) {
            return candidate
        }

        let searched = candidates.map(\.path).joined(separator: ", ")
        throw RackError.ioError(
            path: packageRoot.path,
            detail: "Unable to locate built cmdrack executable (searched: \(searched))."
        )
    }

    static func makeIsolatedRoot(prefix: String = "cmdrack-cli-test") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func isolatedEnvironment(
        root: URL,
        extra: [String: String] = [:]
    ) -> [String: String] {
        let hostEnv = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": root.path,
            "CMDRACK_TEST_ROOT": root.path,
            "TMPDIR": hostEnv["TMPDIR"] ?? FileManager.default.temporaryDirectory.path,
        ]

        // Preserve LLVM coverage profile directory cleanly with unique per-PID filenames
        // so parallel child processes never clobber the test runner's `.profraw`.
        if let parentProfile = hostEnv["LLVM_PROFILE_FILE"], !parentProfile.isEmpty {
            let profileDir = URL(fileURLWithPath: parentProfile).deletingLastPathComponent()
            let childPattern =
                profileDir
                .appendingPathComponent("cmdrack-child-%p-%m.profraw", isDirectory: false)
                .path
            env["LLVM_PROFILE_FILE"] = childPattern
        }

        for (key, value) in extra {
            env[key] = value
        }
        return env
    }

    static func runCLI(
        arguments: [String],
        root: URL,
        extraEnv: [String: String] = [:]
    ) throws -> CLIRunResult {
        let binaryURL = try locateCmdRackBinary()
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = arguments
        process.environment = isolatedEnvironment(root: root, extra: extraEnv)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()

        // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let stdoutBox = DataBox()
        let stderrBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        return CLIRunResult(
            exitCode: process.terminationStatus,
            stdout: stdoutBox.data,
            stderr: stderrBox.data
        )
    }

    /// Populates a realistic isolated fixture with `state.db`, `catalog.db`, fake `brew`/`vfox` scripts,
    /// `brew.env`, and `.zshrc` (including a version manager conflict and optimal init order).
    static func createPopulatedFixture(
        root: URL,
        staleSync: Bool = false,
        extraBrewRecords: [BrewCatalogRecord] = [],
        includeSecretInDesc: Bool = false
    ) throws -> AppPaths {
        let paths = AppPaths.isolated(root: root, environment: [:])
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }

        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)

        let secretSuffix =
            includeSecretInDesc
            ? " \u{1B}[31mghp_AnsiAdjacentSecret987654\u{1B}[0m\u{0007}\u{202E} https://alice:s3cr3t@proxy.local:8080 ghp_SecretToken1234567890 "
                + String(repeating: "x", count: 240)
            : ""

        var formulae: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .formula,
                token: "jq",
                fullName: "jq",
                displayName: "jq",
                desc: "Lightweight and flexible command-line JSON processor.\(secretSuffix)",
                version: "1.7.1",
                tap: "homebrew/core"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "node",
                fullName: "node",
                displayName: "node",
                aliasesText: "node@22 nodejs",
                desc: "Platform built on V8 to build network applications.",
                version: "22.14.0",
                tap: "homebrew/core",
                runtimeOwner: "vfox"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "node_exporter",
                fullName: "node_exporter",
                displayName: "node_exporter",
                desc: "Prometheus exporter for machine metrics.",
                version: "1.9.0",
                tap: "homebrew/core"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "python@3.13",
                fullName: "python@3.13",
                displayName: "python@3.13",
                desc: "Interpreted, interactive, object-oriented programming language.",
                version: "3.13.2",
                tap: "homebrew/core",
                runtimeOwner: "vfox"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "ripgrep",
                fullName: "ripgrep",
                displayName: "ripgrep",
                desc: "Search tool like grep and The Silver Searcher.",
                version: "14.1.1",
                tap: "homebrew/core"
            ),
        ]
        formulae.append(contentsOf: extraBrewRecords.filter { $0.kind == .formula })

        var casks: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .cask,
                token: "coteditor",
                fullName: "coteditor",
                displayName: "CotEditor",
                desc: "Plain-text editor for web pages, program source codes and more.",
                version: "5.1.0",
                tap: "homebrew/cask",
                hasPkgArtifact: false
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "docker-desktop",
                fullName: "docker-desktop",
                displayName: "Docker Desktop",
                desc: "App to build and share containerized applications and microservices.",
                version: "4.40.0",
                tap: "homebrew/cask",
                hasPkgArtifact: true
            ),
        ]
        casks.append(contentsOf: extraBrewRecords.filter { $0.kind == .cask })

        try catalogStore.replaceBrewCatalog(kind: .formula, records: formulae)
        try catalogStore.replaceBrewCatalog(kind: .cask, records: casks)

        let now = Date()
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .formula,
                token: "jq",
                tap: "homebrew/core",
                installedVersion: "1.7.1",
                outdated: false,
                updatedAt: now
            ),
            InstalledInventoryRecord(
                kind: .formula,
                token: "ripgrep",
                tap: "homebrew/core",
                installedVersion: "14.1.0",
                outdated: true,
                updatedAt: now
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.1.0",
                outdated: false,
                appPaths: [paths.defaultApplicationsDirectoryURL.appendingPathComponent("CotEditor.app").path],
                updatedAt: now
            ),
        ])

        try catalogStore.replaceVfoxPlugins([
            VfoxPluginRecord(
                name: "nodejs",
                description: "Node.js runtime plugin for vfox.\(secretSuffix)",
                homepage: "https://nodejs.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "python",
                description: "Python runtime plugin for vfox.",
                homepage: "https://python.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "golang",
                description: "Go runtime plugin for vfox.",
                homepage: "https://go.dev",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
        ])

        let syncTimestamp = staleSync ? now.addingTimeInterval(-86_400) : now
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .brewFormula,
                endpointURL: "https://formulae.brew.sh/api/formula.json",
                etag: "\"f-v1\"",
                lastOKAt: syncTimestamp,
                durationMS: 120,
                recordCount: formulae.count
            )
        )
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .brewCask,
                endpointURL: "https://formulae.brew.sh/api/cask.json",
                etag: "\"c-v1\"",
                lastOKAt: syncTimestamp,
                durationMS: 95,
                recordCount: casks.count
            )
        )
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .vfoxRegistry,
                endpointURL: VfoxService.defaultRegistryAddress,
                etag: "\"v-v1\"",
                lastOKAt: syncTimestamp,
                durationMS: 80,
                recordCount: 3
            )
        )

        let encoder = ActionPlan.makeJSONEncoder()
        let brewDoctor = BrewDoctorReport(
            ok: false,
            tier: 1,
            findings: [
                BrewDoctorFinding(text: "Unlinked keg detected: example-keg.", tier: 1)
            ],
            updatedAt: now
        )
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .brewDoctor,
                payloadJSON: String(decoding: try encoder.encode(brewDoctor), as: UTF8.self),
                ok: false,
                updatedAt: now
            )
        )

        let vfoxDoctor = VfoxDoctorReport(
            ok: true,
            findings: [],
            updatedAt: now
        )
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .vfoxDoctor,
                payloadJSON: String(decoding: try encoder.encode(vfoxDoctor), as: UTF8.self),
                ok: true,
                updatedAt: now
            )
        )

        let vulnsReport = BrewVulnsReport(
            findings: [
                BrewVulnerabilityFinding(
                    formula: "openssl@3",
                    version: "3.4.0",
                    vulnerabilities: [
                        BrewVulnerabilityEntry(
                            id: "CVE-2026-0001",
                            severity: "HIGH",
                            summary: "Test vulnerability",
                            fixedVersions: ["3.4.1"]
                        )
                    ]
                )
            ],
            checked: 3,
            complete: true,
            updatedAt: now
        )
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .brewVulns,
                payloadJSON: String(decoding: try encoder.encode(vulnsReport), as: UTF8.self),
                ok: false,
                updatedAt: now
            )
        )

        try stateStore.setProxyMode(.manual)
        try stateStore.upsertLaunchAlias(
            LaunchAlias(
                alias: "ce",
                targetPath: paths.defaultApplicationsDirectoryURL.appendingPathComponent("CotEditor.app").path,
                bundleID: "com.coteditor.CotEditor",
                caskToken: "coteditor",
                origin: .autoCask,
                enabled: true,
                syncTerminalFunc: true,
                createdAt: now,
                updatedAt: now
            )
        )
        try stateStore.upsertLaunchAlias(
            LaunchAlias(
                alias: "gh",
                targetPath: paths.defaultApplicationsDirectoryURL.appendingPathComponent("Ghostty.app").path,
                bundleID: "com.mitchellh.ghostty",
                caskToken: nil,
                origin: .manual,
                enabled: true,
                syncTerminalFunc: true,
                createdAt: now,
                updatedAt: now
            )
        )

        // Write `brew.env` with manual proxy (including credential to verify zero leakage).
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "http_proxy=http://user:secretpass@127.0.0.1:7890\nhttps_proxy=http://user:secretpass@127.0.0.1:7890\n"
            .write(to: paths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)

        // Write Zsh startup files with optimal order (brew shellenv before vfox activate zsh).
        let zshrcContent = """
            eval "$(/opt/homebrew/bin/brew shellenv)"
            eval "$(vfox activate zsh)"
            # >>> cmdrack initialize >>>
            # Managed by CmdRack
            [ -f "$HOME/.config/cmdrack/shell.zsh" ] && source "$HOME/.config/cmdrack/shell.zsh"
            # <<< cmdrack initialize <<<
            """
        try zshrcContent.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        // Install fake `brew` and `vfox` executables inside `<root>/opt/homebrew/bin/`.
        try installFakeEngineBinaries(paths: paths)
        return paths
    }

    static func installFakeEngineBinaries(paths: AppPaths) throws {
        let binDir = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let fakeBrew = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              echo "Homebrew 7.0.21"
              exit 0
            fi
            if [ "$1" = "search" ]; then
              echo "==> Formulae"
              echo "jq  node"
              echo "==> Casks"
              echo "coteditor"
              exit 0
            fi
            exit 0
            """
        let brewURL = paths.homebrewExecutableURL
        try fakeBrew.write(to: brewURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: brewURL.path)

        let fakeVfox = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              echo "vfox version 1.1.1"
              exit 0
            fi
            if [ "$1" = "config" ] && [ "$2" = "--list" ]; then
              echo "proxy.enable = true"
              echo "proxy.url = http://127.0.0.1:7890"
              echo "storage.sdkPath = "
              exit 0
            fi
            if [ "$1" = "current" ] && [ "$2" = "--json" ]; then
              echo '{"sdks":[{"sdk":"nodejs","required":"22.14.0","scope":"global","installed":true,"active":"22.14.0"},{"sdk":"python","required":null,"scope":null,"installed":false,"active":null}]}'
              exit 0
            fi
            if [ "$1" = "ls" ]; then
              echo "nodejs"
              echo "  22.14.0"
              exit 0
            fi
            exit 0
            """
        let vfoxURL = paths.vfoxExecutableURL
        try fakeVfox.write(to: vfoxURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: vfoxURL.path)

        // Create fake installed vfox plugin directory for `nodejs`.
        let nodePluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        try FileManager.default.createDirectory(at: nodePluginDir, withIntermediateDirectories: true)
    }

    static func parseJSONObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dict = object as? [String: Any] else {
            throw RackError.jsonDecodeFailed(source: "test", detail: "Expected top-level JSON object.")
        }
        return dict
    }
}

/// Interactive line-delimited JSON-RPC 2.0 client talking to a spawned `cmdrack mcp-server` process.
private final class MCPStdioSession {
    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private var readBuffer = Data()
    private(set) var rawStdoutLines: [Data] = []
    private var isClosed = false

    init(root: URL, extraEnv: [String: String] = [:]) throws {
        let binaryURL = try CLITestHarness.locateCmdRackBinary()
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["mcp-server"]
        process.environment = CLITestHarness.isolatedEnvironment(root: root, extra: extraEnv)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading
    }

    func sendNotification(method: String, params: [String: Any]? = nil) throws {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
        ]
        if let params {
            payload["params"] = params
        }
        try writeJSONLine(payload)
    }

    func sendRequest(id: Int, method: String, params: [String: Any] = [:]) throws -> (
        rawLine: Data, json: [String: Any]
    ) {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        try writeJSONLine(payload)
        let line = try readNextLine()
        rawStdoutLines.append(line)
        let json = try CLITestHarness.parseJSONObject(line)
        return (line, json)
    }

    func initializeHandshake() throws -> [String: Any] {
        let (_, initResp) = try sendRequest(
            id: 1,
            method: "initialize",
            params: [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "cmdrack-test-client", "version": "1.0.0"],
            ]
        )
        try sendNotification(method: "notifications/initialized")
        return initResp
    }

    @discardableResult
    func closeAndWait() -> (exitCode: Int32, remainingStdout: Data, stderr: Data) {
        if !isClosed {
            isClosed = true
            try? stdinHandle.close()
        }
        let remainingStdout = stdoutHandle.readDataToEndOfFile()
        let stderr = stderrHandle.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, remainingStdout, stderr)
    }

    deinit {
        if !isClosed {
            try? stdinHandle.close()
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    private func writeJSONLine(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
    }

    private func readNextLine() throws -> Data {
        let newline: UInt8 = 0x0A
        while true {
            if let newlineIndex = readBuffer.firstIndex(of: newline) {
                let line = Data(readBuffer[..<newlineIndex])
                readBuffer = Data(readBuffer[readBuffer.index(after: newlineIndex)...])
                return line
            }
            let chunk = stdoutHandle.availableData
            if chunk.isEmpty {
                throw RackError.ioError(path: "mcp-stdout", detail: "Unexpected EOF before JSON-RPC response line.")
            }
            readBuffer.append(chunk)
        }
    }
}

// MARK: - CLI Subcommand End-to-End Tests

@Suite("CmdRack CLI Subcommands")
struct CmdRackCLICommandTests {
    @Test("status --json degrades gracefully on cold-start empty root")
    func statusColdStartJSON() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-status-cold")
        defer { try? FileManager.default.removeItem(at: root) }

        let result = try CLITestHarness.runCLI(arguments: ["status", "--json"], root: root)
        #expect(result.exitCode == CLIExitCode.success.rawValue)
        #expect(result.stdout.count <= CLITestHarness.maxEnvelopeBytes)

        let json = try CLITestHarness.parseJSONObject(result.stdout)
        #expect(json["ok"] as? Bool == true)
        #expect(json["catalog_ready"] as? Bool == false)
        #expect(json["degraded"] as? Bool == true)
        #expect(json["stale"] as? Bool == true)
        #expect(json["truncated"] as? Bool == false)

        let data = try #require(json["data"] as? [String: Any])
        #expect(data["version"] as? String == RackCoreInfo.version)
        let homebrew = try #require(data["homebrew"] as? [String: Any])
        #expect(homebrew["status"] as? String == HomebrewProbeStatus.notInstalled.rawValue)
        let vfox = try #require(data["vfox"] as? [String: Any])
        #expect(vfox["installed"] as? Bool == false)

        // Verify read-only invariant: cold-start status must NOT create state.db or catalog.db.
        let paths = AppPaths.isolated(root: root)
        #expect(!FileManager.default.fileExists(atPath: paths.stateDBURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.catalogDBURL.path))
    }

    @Test("status reports populated DB, proxy, Zsh order, and human-readable output")
    func statusPopulatedAndHumanReadable() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-status-pop")
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try CLITestHarness.createPopulatedFixture(root: root, staleSync: false)

        let jsonResult = try CLITestHarness.runCLI(arguments: ["status", "--json"], root: root)
        #expect(jsonResult.exitCode == CLIExitCode.success.rawValue)
        #expect(jsonResult.stdout.count <= CLITestHarness.maxEnvelopeBytes)
        #expect(!jsonResult.stdoutString.contains("secretpass"))

        let json = try CLITestHarness.parseJSONObject(jsonResult.stdout)
        #expect(json["ok"] as? Bool == true)
        #expect(json["catalog_ready"] as? Bool == true)
        #expect(json["degraded"] as? Bool == false)
        #expect(json["stale"] as? Bool == false)

        let data = try #require(json["data"] as? [String: Any])
        let homebrew = try #require(data["homebrew"] as? [String: Any])
        #expect(homebrew["status"] as? String == HomebrewProbeStatus.ready.rawValue)
        #expect(homebrew["version"] as? String == "7.0.21")

        let vfox = try #require(data["vfox"] as? [String: Any])
        #expect(vfox["installed"] as? Bool == true)
        #expect(vfox["version"] as? String == "1.1.1")

        let proxy = try #require(data["proxy"] as? [String: Any])
        #expect(proxy["mode"] as? String == ProxyMode.manual.rawValue)
        #expect(proxy["brew_env_configured"] as? Bool == true)
        #expect(proxy["vfox_proxy_enabled"] as? Bool == true)

        let zsh = try #require(data["zsh"] as? [String: Any])
        #expect(zsh["init_order_status"] as? String == ShellInitOrderStatus.optimal.rawValue)
        #expect(zsh["has_managed_fence"] as? Bool == true)

        let diagnostics = try #require(data["diagnostics"] as? [String: Any])
        let vulns = try #require(diagnostics["brew_vulns"] as? [String: Any])
        #expect(vulns["high_severity_fixable_count"] as? Int == 1)

        // Human-readable (non-JSON) output path.
        let humanResult = try CLITestHarness.runCLI(arguments: ["status"], root: root)
        #expect(humanResult.exitCode == CLIExitCode.success.rawValue)
        #expect(humanResult.stdoutString.contains("CmdRack \(RackCoreInfo.version)"))
        #expect(humanResult.stdoutString.contains("Homebrew: ready"))
    }

    @Test("search classifies runtimes, sanitizes descriptions, and enforces 8 KB budget")
    func searchPopulatedSanitizedAndBudgeted() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-search-pop")
        defer { try? FileManager.default.removeItem(at: root) }

        var extraRecords: [BrewCatalogRecord] = []
        for idx in 1...40 {
            extraRecords.append(
                BrewCatalogRecord(
                    kind: .formula,
                    token: "jq-plugin-\(idx)",
                    fullName: "jq-plugin-\(idx)",
                    displayName: "jq-plugin-\(idx)",
                    desc: "Plugin number \(idx) for jq " + String(repeating: "description ", count: 14),
                    version: "1.0.\(idx)",
                    tap: "homebrew/core"
                )
            )
        }
        _ = try CLITestHarness.createPopulatedFixture(
            root: root,
            extraBrewRecords: extraRecords,
            includeSecretInDesc: true
        )

        // 1. Runtime guardrail classification on `node` (redirect to vfox) vs `node_exporter` (stays brew).
        let nodeResult = try CLITestHarness.runCLI(arguments: ["search", "node", "--json"], root: root)
        #expect(nodeResult.exitCode == CLIExitCode.success.rawValue)
        #expect(nodeResult.stdout.count <= CLITestHarness.maxEnvelopeBytes)

        let nodeJSON = try CLITestHarness.parseJSONObject(nodeResult.stdout)
        #expect(nodeJSON["ok"] as? Bool == true)
        #expect(nodeJSON["catalog_ready"] as? Bool == true)
        let nodeData = try #require(nodeJSON["data"] as? [String: Any])
        let queryClass = try #require(nodeData["query_classification"] as? [String: Any])
        #expect(queryClass["owner"] as? String == "vfox")
        #expect(queryClass["vfox_plugin"] as? String == "nodejs")

        let nodeItems = try #require(nodeData["items"] as? [[String: Any]])
        let nodeFormula = try #require(nodeItems.first { ($0["token"] as? String) == "node" })
        #expect(nodeFormula["owner"] as? String == "vfox")
        #expect(nodeFormula["vfox_plugin"] as? String == "nodejs")
        #expect(nodeFormula["redirect_guidance"] as? String != nil)

        let exporterFormula = try #require(nodeItems.first { ($0["token"] as? String) == "node_exporter" })
        #expect(exporterFormula["owner"] as? String == "brew")
        #expect(exporterFormula["vfox_plugin"] == nil)

        // 2. Description sanitization, credential redaction, and 8 KB budget truncation on large result set.
        let jqResult = try CLITestHarness.runCLI(
            arguments: ["search", "jq", "--limit", "50", "--json"],
            root: root
        )
        #expect(jqResult.exitCode == CLIExitCode.success.rawValue)
        #expect(jqResult.stdout.count <= CLITestHarness.maxEnvelopeBytes)
        #expect(!jqResult.stdoutString.contains("s3cr3t"))
        #expect(!jqResult.stdoutString.contains("ghp_SecretToken"))
        #expect(!jqResult.stdoutString.contains("ghp_AnsiAdjacentSecret"))
        #expect(!jqResult.stdoutString.contains("\u{1B}"))

        let jqJSON = try CLITestHarness.parseJSONObject(jqResult.stdout)
        #expect(jqJSON["ok"] as? Bool == true)
        #expect(jqJSON["truncated"] as? Bool == true)
        let jqData = try #require(jqJSON["data"] as? [String: Any])
        let jqItems = try #require(jqData["items"] as? [[String: Any]])
        #expect(!jqItems.isEmpty)
        let firstItem = try #require(jqItems.first)
        let desc = try #require(firstItem["desc"] as? String)
        #expect(desc.count <= 200)

        // 3. Human-readable search output & validation errors.
        let humanSearch = try CLITestHarness.runCLI(arguments: ["search", "node", "--limit", "5"], root: root)
        #expect(humanSearch.exitCode == CLIExitCode.success.rawValue)
        #expect(humanSearch.stdoutString.contains("Guardrail:"))

        let invalidLimit = try CLITestHarness.runCLI(
            arguments: ["search", "jq", "--limit", "0", "--json"],
            root: root
        )
        #expect(invalidLimit.exitCode == CLIExitCode.validationError.rawValue)
        let invalidJSON = try CLITestHarness.parseJSONObject(invalidLimit.stdout)
        #expect(invalidJSON["ok"] as? Bool == false)
    }

    @Test("search degrades cleanly on cold-start empty root and fallback brew search")
    func searchColdStartDegradation() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-search-cold")
        defer { try? FileManager.default.removeItem(at: root) }

        let coldEmpty = try CLITestHarness.runCLI(arguments: ["search", "python", "--json"], root: root)
        #expect(coldEmpty.exitCode == CLIExitCode.success.rawValue)
        let coldJSON = try CLITestHarness.parseJSONObject(coldEmpty.stdout)
        #expect(coldJSON["ok"] as? Bool == true)
        #expect(coldJSON["catalog_ready"] as? Bool == false)
        #expect(coldJSON["degraded"] as? Bool == true)

        // Now install only fake `brew` (still no catalog.db) to exercise fallback brew search.
        let paths = AppPaths.isolated(root: root)
        try CLITestHarness.installFakeEngineBinaries(paths: paths)
        let fallbackResult = try CLITestHarness.runCLI(arguments: ["search", "jq", "--json"], root: root)
        #expect(fallbackResult.exitCode == CLIExitCode.success.rawValue)
        let fbJSON = try CLITestHarness.parseJSONObject(fallbackResult.stdout)
        #expect(fbJSON["catalog_ready"] as? Bool == false)
        #expect(fbJSON["degraded"] as? Bool == true)
        let fbData = try #require(fbJSON["data"] as? [String: Any])
        let fbItems = try #require(fbData["items"] as? [[String: Any]])
        #expect(fbItems.contains { ($0["token"] as? String) == "jq" })
        #expect(fbItems.contains { ($0["token"] as? String) == "node" && ($0["owner"] as? String) == "vfox" })
    }

    @Test("plan creates pure-intent 0600 file with deep link and enforces exit code 2 on invalid targets")
    func planCreateConsumeAndValidationErrors() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-plan")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try CLITestHarness.createPopulatedFixture(root: root)

        // 1. Mixed brew + vfox guardrail-redirected install plan.
        let planResult = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target", "jq", "node@22", "coteditor", "--json"],
            root: root
        )
        #expect(planResult.exitCode == CLIExitCode.success.rawValue)
        #expect(planResult.stdout.count <= CLITestHarness.maxEnvelopeBytes)

        let json = try CLITestHarness.parseJSONObject(planResult.stdout)
        #expect(json["ok"] as? Bool == true)
        let data = try #require(json["data"] as? [String: Any])
        let planID = try #require(data["plan_id"] as? String)
        let deepLink = try #require(data["deep_link"] as? String)
        #expect(deepLink == "cmdrack://review-plan/\(planID)")
        #expect(data["expires_at"] as? String != nil)

        // Verify 0o600 permissions on disk and pure-intent consumption via PlanStore.
        let planFileURL = paths.plansDirURL.appendingPathComponent("\(planID).json", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(planFileURL.path)
        #expect(status.exists)
        #expect(!status.isSymlink)
        #expect(status.permissions == 0o600)

        let rawPlanText = try String(contentsOf: planFileURL, encoding: .utf8)
        #expect(!rawPlanText.contains("brew install"))
        #expect(!rawPlanText.contains("--cask"))

        let planStore = PlanStore(paths: paths)
        let consumed = try planStore.consume(planID: planID)
        #expect(consumed.source == .cli)
        #expect(consumed.operations.count == 3)
        #expect(consumed.operations[0] == PlanOperation(engine: .brew, action: .install, target: "jq"))
        #expect(
            consumed.operations[1]
                == PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22")
        )
        #expect(consumed.operations[2] == PlanOperation(engine: .brew, action: .install, target: "coteditor"))

        // 2. switch-sdk plan with --version and --project (human-readable output too).
        let switchResult = try CLITestHarness.runCLI(
            arguments: [
                "plan", "--action", "switch-sdk", "--target", "python",
                "--version", "3.13.2", "--project", root.path,
            ],
            root: root
        )
        #expect(switchResult.exitCode == CLIExitCode.success.rawValue)
        #expect(switchResult.stdoutString.contains("cmdrack://review-plan/"))
        #expect(switchResult.stdoutString.contains("vfox use -p python@3.13.2"))

        // 3. Invalid / empty targets and invalid actions -> exit code 2 + JSON error envelope.
        let emptyTarget = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--json"],
            root: root
        )
        #expect(emptyTarget.exitCode == CLIExitCode.validationError.rawValue)
        let emptyJSON = try CLITestHarness.parseJSONObject(emptyTarget.stdout)
        #expect(emptyJSON["ok"] as? Bool == false)
        let emptyErr = try #require(emptyJSON["error"] as? [String: Any])
        #expect(emptyErr["code"] as? String == "invalid_target")

        let traversalTarget = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target", "../etc/passwd", "--json"],
            root: root
        )
        #expect(traversalTarget.exitCode == CLIExitCode.validationError.rawValue)

        let flagTarget = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target=--force", "--json"],
            root: root
        )
        #expect(flagTarget.exitCode == CLIExitCode.validationError.rawValue)

        let badAction = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "nuke", "--target", "jq", "--json"],
            root: root
        )
        #expect(badAction.exitCode == CLIExitCode.validationError.rawValue)
        let badActionJSON = try CLITestHarness.parseJSONObject(badAction.stdout)
        #expect((badActionJSON["error"] as? [String: Any])?["code"] as? String == "invalid_action")
    }

    @Test("skill export writes SKILL.md to stdout and atomically to --output while blocking symlinks")
    func skillExportStdoutAndAtomicFile() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-skill")
        defer { try? FileManager.default.removeItem(at: root) }

        let expected = AIClientConfigAdapter(paths: AppPaths.isolated(root: root)).exportSkillMarkdown()

        let stdoutResult = try CLITestHarness.runCLI(arguments: ["skill", "export"], root: root)
        #expect(stdoutResult.exitCode == CLIExitCode.success.rawValue)
        #expect(stdoutResult.stdoutString == expected)

        let outputFile = root.appendingPathComponent("skills/cmdrack/SKILL.md", isDirectory: false)
        let fileResult = try CLITestHarness.runCLI(
            arguments: ["skill", "export", "--output", outputFile.path],
            root: root
        )
        #expect(fileResult.exitCode == CLIExitCode.success.rawValue)
        let written = try String(contentsOf: outputFile, encoding: .utf8)
        #expect(written == expected)
        let fileStat = UnsafeDarwinBridge.inspectPath(outputFile.path)
        #expect(fileStat.permissions == 0o600)

        // Symlink guard: refuse overwriting a symlink target.
        let symlinkURL = root.appendingPathComponent("symlink-skill.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outputFile)
        let symlinkResult = try CLITestHarness.runCLI(
            arguments: ["skill", "export", "--output", symlinkURL.path],
            root: root
        )
        #expect(symlinkResult.exitCode == CLIExitCode.generalError.rawValue)
        #expect(symlinkResult.stderrString.contains("config_symlink_detected"))

        // Empty --output validation error -> exit code 2.
        let emptyOutResult = try CLITestHarness.runCLI(
            arguments: ["skill", "export", "--output", "   "],
            root: root
        )
        #expect(emptyOutResult.exitCode == CLIExitCode.validationError.rawValue)
        #expect(emptyOutResult.stderrString.contains("invalid_arguments"))
    }

    @Test(
        "CLI covers cask search, upgrade/uninstall/global switch plans, budget truncation, stale/conflict diagnostics, and corrupted DB errors"
    )
    func cliEdgeCasesAndErrorPaths() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-edge")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try CLITestHarness.createPopulatedFixture(root: root, staleSync: true)

        // Add Zsh version-manager conflict (`nvm`) and stale/errored sync + vfox doctor findings.
        let zshWithConflict = """
            eval "$(/opt/homebrew/bin/brew shellenv)"
            export NVM_DIR="$HOME/.nvm"
            source "$NVM_DIR/nvm.sh"
            eval "$(vfox activate zsh)"
            """
        try zshWithConflict.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        do {
            let dbManager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? dbManager.closeAll() }
            let catalogStore = CatalogStore(databaseManager: dbManager)
            try catalogStore.upsertSyncState(
                SyncStateRecord(
                    source: .brewInstalled,
                    endpointURL: paths.homebrewExecutableURL.path,
                    lastOKAt: nil,
                    lastError: "simulated sync failure token=ghp_SyncErrorSecret123",
                    recordCount: 0
                )
            )
            let vfoxDoctor = VfoxDoctorReport(
                ok: false,
                findings: [
                    VfoxDoctorFinding(id: "path", severity: "warning", message: "PATH order warning")
                ]
            )
            let vfoxJSON = String(decoding: try ActionPlan.makeJSONEncoder().encode(vfoxDoctor), as: UTF8.self)
            try catalogStore.upsertDiagnosticSnapshot(
                DiagnosticSnapshot(source: .vfoxDoctor, payloadJSON: vfoxJSON, ok: false)
            )
        }

        // 1. status reports stale=true, Zsh conflicts, vfox doctor findings, and redacts sync error secrets.
        let staleStatus = try CLITestHarness.runCLI(arguments: ["status", "--json"], root: root)
        #expect(staleStatus.exitCode == CLIExitCode.success.rawValue)
        #expect(!staleStatus.stdoutString.contains("ghp_SyncErrorSecret123"))
        let statusJSON = try CLITestHarness.parseJSONObject(staleStatus.stdout)
        #expect(statusJSON["stale"] as? Bool == true)
        let statusData = try #require(statusJSON["data"] as? [String: Any])
        let zsh = try #require(statusData["zsh"] as? [String: Any])
        #expect((zsh["conflict_count"] as? Int ?? 0) >= 1)
        let diag = try #require(statusData["diagnostics"] as? [String: Any])
        let vfoxDoc = try #require(diag["vfox_doctor"] as? [String: Any])
        #expect(vfoxDoc["finding_count"] as? Int == 1)

        // 2. Search cask (`coteditor`), empty query validation, and zero-match human output.
        let caskSearch = try CLITestHarness.runCLI(arguments: ["search", "coteditor", "--json"], root: root)
        #expect(caskSearch.exitCode == CLIExitCode.success.rawValue)
        let caskData = try #require((try CLITestHarness.parseJSONObject(caskSearch.stdout))["data"] as? [String: Any])
        let caskItems = try #require(caskData["items"] as? [[String: Any]])
        #expect(caskItems.contains { ($0["kind"] as? String) == "cask" && ($0["token"] as? String) == "coteditor" })

        let emptyQuery = try CLITestHarness.runCLI(arguments: ["search", "   ", "--json"], root: root)
        #expect(emptyQuery.exitCode == CLIExitCode.validationError.rawValue)

        let zeroMatchHuman = try CLITestHarness.runCLI(arguments: ["search", "zzznomatchpkg"], root: root)
        #expect(zeroMatchHuman.exitCode == CLIExitCode.success.rawValue)
        #expect(zeroMatchHuman.stdoutString.contains("No matches found"))

        // 3. Plan upgrade, uninstall, global switch-sdk, human guardrail output, invalid version/project, and >8KB truncation.
        let upgradePlan = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "upgrade", "--target", "jq", "node"],
            root: root
        )
        #expect(upgradePlan.exitCode == CLIExitCode.success.rawValue)
        #expect(upgradePlan.stdoutString.contains("Guardrail:"))
        #expect(upgradePlan.stdoutString.contains("brew upgrade jq"))
        #expect(upgradePlan.stdoutString.contains("vfox update nodejs"))

        let uninstallPlan = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "uninstall", "--target", "coteditor", "python@3.13", "--json"],
            root: root
        )
        #expect(uninstallPlan.exitCode == CLIExitCode.success.rawValue)
        #expect(uninstallPlan.stdoutString.contains("brew uninstall --cask coteditor"))
        #expect(uninstallPlan.stdoutString.contains("vfox uninstall python@3.13"))

        let globalSwitch = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "switch-sdk", "--target", "golang", "--version", "1.24.0", "--json"],
            root: root
        )
        #expect(globalSwitch.exitCode == CLIExitCode.success.rawValue)
        #expect(globalSwitch.stdoutString.contains("vfox use -g golang@1.24.0"))

        let badVersion = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target", "node", "--version=--evil", "--json"],
            root: root
        )
        #expect(badVersion.exitCode == CLIExitCode.validationError.rawValue)

        let badProject = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "switch-sdk", "--target", "node", "--project", "/tmp/bad\npath", "--json"],
            root: root
        )
        #expect(badProject.exitCode == CLIExitCode.validationError.rawValue)

        var manyTargets: [String] = []
        for idx in 1...75 {
            manyTargets.append("sample-package-long-identifier-name-\(idx)")
        }
        let largePlan = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target"] + manyTargets + ["--json"],
            root: root
        )
        #expect(largePlan.exitCode == CLIExitCode.success.rawValue)
        #expect(largePlan.stdout.count <= CLITestHarness.maxEnvelopeBytes)
        let largePlanJSON = try CLITestHarness.parseJSONObject(largePlan.stdout)
        #expect(largePlanJSON["truncated"] as? Bool == true)

        // 4. Malformed diagnostics JSON fallback + corrupted catalog.db -> structured RackError exit code 1.
        do {
            let dbManager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? dbManager.closeAll() }
            let catalogStore = CatalogStore(databaseManager: dbManager)
            try catalogStore.upsertDiagnosticSnapshot(
                DiagnosticSnapshot(source: .brewDoctor, payloadJSON: "{not-json", ok: false)
            )
            try catalogStore.upsertDiagnosticSnapshot(
                DiagnosticSnapshot(source: .vfoxDoctor, payloadJSON: "{not-json", ok: false)
            )
            try catalogStore.upsertDiagnosticSnapshot(
                DiagnosticSnapshot(source: .brewVulns, payloadJSON: "{not-json", ok: false)
            )
        }
        let fallbackDiagStatus = try CLITestHarness.runCLI(arguments: ["status", "--json"], root: root)
        #expect(fallbackDiagStatus.exitCode == CLIExitCode.success.rawValue)

        // Corrupt catalog.db bytes to verify RackError.databaseError handling across CLI subcommands.
        try Data("not-a-sqlite-database".utf8).write(to: paths.catalogDBURL)
        for cmd in [
            ["status", "--json"], ["search", "jq", "--json"],
            ["plan", "--action", "install", "--target", "jq", "--json"],
        ] {
            let corruptRes = try CLITestHarness.runCLI(arguments: cmd, root: root)
            #expect(corruptRes.exitCode == CLIExitCode.generalError.rawValue)
            let errJSON = try CLITestHarness.parseJSONObject(corruptRes.stdout)
            #expect(errJSON["ok"] as? Bool == false)
            #expect((errJSON["error"] as? [String: Any])?["code"] as? String == "database_error")
        }
    }
}

// MARK: - MCP Protocol End-to-End Tests

@Suite("CmdRack MCP Server Protocol")
struct MCPProtocolTests {
    @Test("handshake exposes strictly 4 tools, 0 resources, and tools/list compact JSON <= 3,600 bytes")
    func mcpHandshakeToolsListAndZeroResources() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-handshake")
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try MCPStdioSession(root: root)
        let initResp = try session.initializeHandshake()

        let initResult = try #require(initResp["result"] as? [String: Any])
        let serverInfo = try #require(initResult["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "cmdrack")
        #expect(serverInfo["version"] as? String == RackCoreInfo.version)

        let capabilities = try #require(initResult["capabilities"] as? [String: Any])
        #expect(capabilities["tools"] != nil)
        #expect(capabilities["resources"] == nil)
        #expect(capabilities["prompts"] == nil)

        // tools/list: assert strictly 4 tools, exact annotations, and compact UTF-8 bytes <= 3,600.
        let (toolsRawLine, toolsResp) = try session.sendRequest(id: 2, method: "tools/list")
        #expect(
            toolsRawLine.count <= CLITestHarness.maxToolsListBytes,
            "tools/list response was \(toolsRawLine.count) bytes, exceeding 3,600 byte limit"
        )

        let toolsResult = try #require(toolsResp["result"] as? [String: Any])
        let tools = try #require(toolsResult["tools"] as? [[String: Any]])
        #expect(tools.count == 4)

        let names = tools.compactMap { $0["name"] as? String }
        #expect(
            names == [
                "rack_inspect_env",
                "rack_search_and_classify",
                "rack_inventory",
                "rack_plan_action",
            ]
        )

        for tool in tools {
            let name = try #require(tool["name"] as? String)
            let annotations = try #require(tool["annotations"] as? [String: Any])
            if name == "rack_plan_action" {
                #expect(annotations["readOnlyHint"] as? Bool == false)
                #expect(annotations["destructiveHint"] as? Bool == false)
                #expect(annotations["idempotentHint"] as? Bool == false)
            } else {
                #expect(annotations["readOnlyHint"] as? Bool == true)
                #expect(annotations["destructiveHint"] as? Bool == false)
                #expect(annotations["idempotentHint"] as? Bool == true)
            }
        }

        // resources/list must be rejected (0 Resources advertised or registered).
        let (_, resourcesResp) = try session.sendRequest(id: 3, method: "resources/list")
        let rpcError = try #require(resourcesResp["error"] as? [String: Any])
        #expect(rpcError["code"] as? Int == -32601)

        let outcome = session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)
        for line in session.rawStdoutLines {
            let parsed = try CLITestHarness.parseJSONObject(line)
            #expect(parsed["jsonrpc"] as? String == "2.0")
        }
    }

    @Test("all 4 MCP tools work cleanly against cold-start empty root with audit log")
    func mcpAllToolsColdStart() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-cold")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        // 1. rack_inspect_env
        let (_, inspectResp) = try session.sendRequest(
            id: 10,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": ["include_vulns": true]]
        )
        let inspectPayload = try extractToolEnvelope(from: inspectResp, expectError: false)
        #expect(inspectPayload["ok"] as? Bool == true)
        #expect(inspectPayload["catalog_ready"] as? Bool == false)
        #expect(inspectPayload["degraded"] as? Bool == true)

        // 2. rack_search_and_classify
        let (_, searchResp) = try session.sendRequest(
            id: 11,
            method: "tools/call",
            params: ["name": "rack_search_and_classify", "arguments": ["query": "node", "limit": 5]]
        )
        let searchPayload = try extractToolEnvelope(from: searchResp, expectError: false)
        #expect(searchPayload["ok"] as? Bool == true)
        #expect(searchPayload["catalog_ready"] as? Bool == false)
        #expect(searchPayload["degraded"] as? Bool == true)
        let searchData = try #require(searchPayload["data"] as? [String: Any])
        let queryClass = try #require(searchData["query_classification"] as? [String: Any])
        #expect(queryClass["owner"] as? String == "vfox")
        #expect(queryClass["vfox_plugin"] as? String == "nodejs")

        // 3. rack_inventory
        let (_, invResp) = try session.sendRequest(
            id: 12,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "all"]]
        )
        let invPayload = try extractToolEnvelope(from: invResp, expectError: false)
        #expect(invPayload["ok"] as? Bool == true)
        #expect(invPayload["degraded"] as? Bool == true)

        // 4. rack_plan_action (valid + invalid)
        let (_, planResp) = try session.sendRequest(
            id: 13,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": ["action": "install", "targets": ["jq"]],
            ]
        )
        let planPayload = try extractToolEnvelope(from: planResp, expectError: false)
        #expect(planPayload["ok"] as? Bool == true)
        let planData = try #require(planPayload["data"] as? [String: Any])
        let planID = try #require(planData["plan_id"] as? String)
        let deepLink = try #require(planData["deep_link"] as? String)
        #expect(deepLink == "cmdrack://review-plan/\(planID)")

        let (_, invalidPlanResp) = try session.sendRequest(
            id: 14,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": ["action": "install", "targets": ["../escape"]],
            ]
        )
        let invalidPlanPayload = try extractToolEnvelope(from: invalidPlanResp, expectError: true)
        #expect(invalidPlanPayload["ok"] as? Bool == false)
        #expect((invalidPlanPayload["error"] as? [String: Any])?["code"] as? String == "invalid_target")

        let outcome = session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)

        // Verify mcp.jsonl audit entries (5 calls recorded, 0o600, each line < 4 KB).
        let logStat = UnsafeDarwinBridge.inspectPath(paths.mcpLogFileURL.path)
        #expect(logStat.exists)
        #expect(logStat.permissions == 0o600)

        let rawLog = try String(contentsOf: paths.mcpLogFileURL, encoding: .utf8)
        let lines = rawLog.split(whereSeparator: \.isNewline)
        #expect(lines.count == 5)
        for line in lines {
            #expect(line.utf8.count < DiagnosticsLogger.maxAuditEntryBytes)
        }

        let logger = DiagnosticsLogger(processRole: .mcp, paths: paths)
        let entries = try logger.readMCPAuditEntries(limit: 20)
        #expect(entries.count == 5)
        #expect(
            entries.map(\.tool) == [
                "rack_inspect_env",
                "rack_search_and_classify",
                "rack_inventory",
                "rack_plan_action",
                "rack_plan_action",
            ])
        #expect(entries[4].ok == false)
        #expect(entries[4].errorCode == "invalid_target")
    }

    @Test("all 4 MCP tools work end-to-end against populated DB with pagination, deep links, and error handling")
    func mcpAllToolsPopulatedFixture() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-populated")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try CLITestHarness.createPopulatedFixture(
            root: root,
            staleSync: false,
            includeSecretInDesc: true
        )

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        // 1. rack_inspect_env (with and without vulns)
        let (_, inspectWithVulns) = try session.sendRequest(
            id: 20,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": ["include_vulns": true]]
        )
        let envWithVulns = try extractToolEnvelope(from: inspectWithVulns, expectError: false)
        #expect(envWithVulns["catalog_ready"] as? Bool == true)
        #expect(envWithVulns["degraded"] as? Bool == false)
        let envData = try #require(envWithVulns["data"] as? [String: Any])
        let diagWith = try #require(envData["diagnostics"] as? [String: Any])
        #expect(diagWith["brew_vulns"] != nil)

        let (_, inspectNoVulns) = try session.sendRequest(
            id: 21,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": ["include_vulns": false]]
        )
        let envNoVulns = try extractToolEnvelope(from: inspectNoVulns, expectError: false)
        let diagWithout = try #require((envNoVulns["data"] as? [String: Any])?["diagnostics"] as? [String: Any])
        #expect(diagWithout["brew_vulns"] == nil)

        // 2. rack_search_and_classify (sanitized desc + guardrail)
        let (_, searchResp) = try session.sendRequest(
            id: 22,
            method: "tools/call",
            params: ["name": "rack_search_and_classify", "arguments": ["query": "jq", "limit": 10]]
        )
        let searchPayload = try extractToolEnvelope(from: searchResp, expectError: false)
        let searchData = try #require(searchPayload["data"] as? [String: Any])
        let searchItems = try #require(searchData["items"] as? [[String: Any]])
        let jqItem = try #require(searchItems.first { ($0["token"] as? String) == "jq" })
        #expect(jqItem["owner"] as? String == "brew")
        #expect(jqItem["installed"] as? Bool == true)
        let jqDesc = try #require(jqItem["desc"] as? String)
        #expect(jqDesc.count <= 200)
        #expect(!jqDesc.contains("s3cr3t"))
        #expect(!jqDesc.contains("ghp_SecretToken"))

        // 3. rack_inventory across scopes and pagination
        let (_, invPage1) = try session.sendRequest(
            id: 23,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "all", "limit": 2, "offset": 0]]
        )
        let page1Payload = try extractToolEnvelope(from: invPage1, expectError: false)
        let page1Data = try #require(page1Payload["data"] as? [String: Any])
        #expect(page1Data["has_more"] as? Bool == true)
        #expect((page1Data["items"] as? [[String: Any]])?.count == 2)

        let (_, invVfox) = try session.sendRequest(
            id: 24,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "vfox", "filter": "node"]]
        )
        let vfoxPayload = try extractToolEnvelope(from: invVfox, expectError: false)
        let vfoxItems = try #require((vfoxPayload["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(vfoxItems.count == 1)
        #expect(vfoxItems[0]["name"] as? String == "nodejs")
        #expect(vfoxItems[0]["version"] as? String == "22.14.0")

        let (_, invAliases) = try session.sendRequest(
            id: 25,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "aliases"]]
        )
        let aliasPayload = try extractToolEnvelope(from: invAliases, expectError: false)
        let aliasItems = try #require((aliasPayload["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(aliasItems.count == 2)

        // 4. rack_plan_action (install mixed targets + switch_sdk + error cases)
        let (_, planResp) = try session.sendRequest(
            id: 26,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "install",
                    "targets": ["node@22", "jq"],
                ],
            ]
        )
        let planPayload = try extractToolEnvelope(from: planResp, expectError: false)
        let planData = try #require(planPayload["data"] as? [String: Any])
        let planID = try #require(planData["plan_id"] as? String)
        let deepLink = try #require(planData["deep_link"] as? String)
        #expect(deepLink == "cmdrack://review-plan/\(planID)")

        let planFile = paths.plansDirURL.appendingPathComponent("\(planID).json", isDirectory: false)
        #expect(UnsafeDarwinBridge.inspectPath(planFile.path).permissions == 0o600)
        let consumed = try PlanStore(paths: paths).consume(planID: planID)
        #expect(consumed.source == .mcp)
        #expect(consumed.operations.count == 2)
        #expect(consumed.operations[0].engine == .vfox)
        #expect(consumed.operations[0].target == "nodejs")
        #expect(consumed.operations[0].version == "22")
        #expect(consumed.operations[1].engine == .brew)
        #expect(consumed.operations[1].target == "jq")

        let (_, switchResp) = try session.sendRequest(
            id: 27,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "switch_sdk",
                    "targets": ["python"],
                    "version": "3.13.2",
                    "project_path": root.path,
                ],
            ]
        )
        let switchPayload = try extractToolEnvelope(from: switchResp, expectError: false)
        let switchPlanID = try #require((switchPayload["data"] as? [String: Any])?["plan_id"] as? String)
        let switchConsumed = try PlanStore(paths: paths).consume(planID: switchPlanID)
        #expect(switchConsumed.operations.first?.action == .switchSDK)
        #expect(switchConsumed.operations.first?.projectPath == root.path)

        // Argument type / scope validation error checks.
        let (_, badScopeResp) = try session.sendRequest(
            id: 28,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "unknown"]]
        )
        let badScopePayload = try extractToolEnvelope(from: badScopeResp, expectError: true)
        #expect(badScopePayload["ok"] as? Bool == false)

        let (_, missingQueryResp) = try session.sendRequest(
            id: 29,
            method: "tools/call",
            params: ["name": "rack_search_and_classify", "arguments": [:]]
        )
        let missingQueryPayload = try extractToolEnvelope(from: missingQueryResp, expectError: true)
        #expect(missingQueryPayload["ok"] as? Bool == false)

        let outcome = session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)

        // Every stdout line must be valid JSON-RPC 2.0 (zero stdout pollution).
        for line in session.rawStdoutLines {
            let parsed = try CLITestHarness.parseJSONObject(line)
            #expect(parsed["jsonrpc"] as? String == "2.0")
        }

        // Verify audit log captured all 10 tool calls without leaking credentials.
        let rawAudit = try String(contentsOf: paths.mcpLogFileURL, encoding: .utf8)
        #expect(!rawAudit.contains("secretpass"))
        #expect(!rawAudit.contains("s3cr3t"))
        let auditEntries = try DiagnosticsLogger(processRole: .mcp, paths: paths).readMCPAuditEntries(limit: 50)
        #expect(auditEntries.count == 10)
    }

    @Test("MCP validates all argument types, inventory filters/scopes, and catches RackError into isError results")
    func mcpArgumentValidationAndRackErrorHandling() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-errors")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try CLITestHarness.createPopulatedFixture(root: root)
        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        // Default omitted optional arguments (include_vulns omitted, scope omitted) + brew scope + filters.
        let (_, defaultInspect) = try session.sendRequest(
            id: 40,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": [:]]
        )
        #expect((try extractToolEnvelope(from: defaultInspect, expectError: false))["ok"] as? Bool == true)

        let (_, defaultInv) = try session.sendRequest(
            id: 41,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": [:]]
        )
        #expect((try extractToolEnvelope(from: defaultInv, expectError: false))["ok"] as? Bool == true)

        let (_, brewInv) = try session.sendRequest(
            id: 42,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "brew", "filter": "homebrew/cask"]]
        )
        let brewInvItems = try #require(
            ((try extractToolEnvelope(from: brewInv, expectError: false))["data"] as? [String: Any])?["items"]
                as? [[String: Any]]
        )
        #expect(brewInvItems.count == 1)

        let (_, aliasFilterInv) = try session.sendRequest(
            id: 43,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "aliases", "filter": "CotEditor.app"]]
        )
        let aliasFilterItems = try #require(
            ((try extractToolEnvelope(from: aliasFilterInv, expectError: false))["data"] as? [String: Any])?["items"]
                as? [[String: Any]]
        )
        #expect(aliasFilterItems.count == 1)

        // Argument type / range validation cases returning isError: true with structured JSON.
        let invalidCalls: [(Int, String, [String: Any])] = [
            (44, "rack_inspect_env", ["include_vulns": "yes"]),
            (45, "rack_search_and_classify", ["query": 123]),
            (46, "rack_search_and_classify", ["query": "jq", "limit": "ten"]),
            (47, "rack_inventory", ["scope": 42]),
            (48, "rack_inventory", ["limit": 0]),
            (49, "rack_inventory", ["offset": -1]),
            (50, "rack_plan_action", ["action": "install"]),
            (51, "rack_plan_action", ["action": "install", "targets": "jq"]),
            (52, "rack_plan_action", ["action": "install", "targets": [123]]),
        ]
        for (reqID, toolName, args) in invalidCalls {
            let (_, resp) = try session.sendRequest(
                id: reqID,
                method: "tools/call",
                params: ["name": toolName, "arguments": args]
            )
            let errEnvelope = try extractToolEnvelope(from: resp, expectError: true)
            #expect(errEnvelope["ok"] as? Bool == false)
        }

        // Corrupt catalog.db mid-session -> RackError.databaseError caught cleanly as isError: true.
        try Data("corrupted-sqlite-bytes".utf8).write(to: paths.catalogDBURL)
        let (_, corruptResp) = try session.sendRequest(
            id: 53,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": [:]]
        )
        let corruptEnvelope = try extractToolEnvelope(from: corruptResp, expectError: true)
        #expect(corruptEnvelope["ok"] as? Bool == false)
        #expect((corruptEnvelope["error"] as? [String: Any])?["code"] as? String == "database_error")

        let outcome = session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)
    }

    // MARK: - Helpers

    private func extractToolEnvelope(
        from response: [String: Any],
        expectError: Bool
    ) throws -> [String: Any] {
        #expect(response["jsonrpc"] as? String == "2.0")
        #expect(response["error"] == nil)

        let result = try #require(response["result"] as? [String: Any])
        let isError = (result["isError"] as? Bool) ?? false
        #expect(isError == expectError)

        let content = try #require(result["content"] as? [[String: Any]])
        let firstBlock = try #require(content.first)
        #expect(firstBlock["type"] as? String == "text")
        let text = try #require(firstBlock["text"] as? String)
        let textData = Data(text.utf8)
        #expect(
            textData.count <= CLITestHarness.maxEnvelopeBytes,
            "MCP tool JSON envelope was \(textData.count) bytes, exceeding 8,192 byte limit"
        )
        return try CLITestHarness.parseJSONObject(textData)
    }
}

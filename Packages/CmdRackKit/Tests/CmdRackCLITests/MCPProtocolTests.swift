import Darwin
import Foundation
import MachO
import RackCore
import Testing
import os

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

    static func isInstrumentedRuntime() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["DYLD_INSERT_LIBRARIES"]?.contains("tsan") == true
            || env["TSAN_OPTIONS"] != nil
            || env["LLVM_PROFILE_FILE"] != nil
        {
            return true
        }
        // macOS RTLD_DEFAULT == (void *)-2; detects linked libclang_rt.tsan_osx_dynamic.dylib
        // when SwiftPM runs --sanitize=thread without DYLD_INSERT_LIBRARIES.
        let defaultHandle = unsafe UnsafeMutableRawPointer(bitPattern: -2)
        if unsafe dlsym(defaultHandle, "__tsan_init") != nil {
            return true
        }
        // SwiftPM --enable-code-coverage links libclang_rt.profile_osx.a with local symbols,
        // so probe the emitted __DATA/__llvm_prf_cnts Mach-O section instead of dlsym.
        return hasLLVMCoverageSection()
    }

    private static func hasLLVMCoverageSection() -> Bool {
        let imageCount = _dyld_image_count()
        for index in 0..<imageCount {
            guard let namePtr = unsafe _dyld_get_image_name(index) else { continue }
            let imageName = unsafe String(cString: namePtr)
            guard imageName.contains("CmdRackCLITests") || imageName.contains("RackCore") else { continue }
            guard let headerPtr = unsafe _dyld_get_image_header(index),
                unsafe headerPtr.pointee.magic == MH_MAGIC_64
            else { continue }
            var sectionSize: UInt = 0
            let hasSection = unsafe headerPtr.withMemoryRebound(to: mach_header_64.self, capacity: 1) { header64 in
                unsafe getsectiondata(header64, "__DATA", "__llvm_prf_cnts", &sectionSize) != nil
            }
            if hasSection {
                return true
            }
        }
        return false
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

    static let defaultCLITimeoutSeconds: TimeInterval = 15.0
    static let defaultMCPRequestTimeoutSeconds: TimeInterval = 15.0
    static let defaultMCPCloseTimeoutSeconds: TimeInterval = 10.0

    static func terminateAndReap(
        _ process: Process,
        exitGroup: DispatchGroup,
        graceSeconds: TimeInterval = 1.5
    ) {
        if process.isRunning {
            process.terminate()
            if exitGroup.wait(timeout: .now() + graceSeconds) == .timedOut, process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exitGroup.wait(timeout: .now() + graceSeconds)
            }
        }
        process.waitUntilExit()
    }

    static func runCLI(
        arguments: [String],
        root: URL,
        extraEnv: [String: String] = [:],
        timeoutSeconds: TimeInterval = CLITestHarness.defaultCLITimeoutSeconds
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

        let exitGroup = DispatchGroup()
        exitGroup.enter()
        process.terminationHandler = { _ in
            exitGroup.leave()
        }

        do {
            try process.run()
        } catch {
            exitGroup.leave()
            throw error
        }

        // Drain stdout and stderr concurrently into lock-protected buffers so pipes can never deadlock
        // and partial diagnostics are available even on timeout.
        let stdoutLock = OSAllocatedUnfairLock(initialState: Data())
        let stderrLock = OSAllocatedUnfairLock(initialState: Data())
        let ioGroup = DispatchGroup()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { ioGroup.leave() }
            while true {
                let chunk = stdoutHandle.availableData
                if chunk.isEmpty { break }
                stdoutLock.withLock { $0.append(chunk) }
            }
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { ioGroup.leave() }
            while true {
                let chunk = stderrHandle.availableData
                if chunk.isEmpty { break }
                stderrLock.withLock { $0.append(chunk) }
            }
        }

        if exitGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            terminateAndReap(process, exitGroup: exitGroup)
            _ = ioGroup.wait(timeout: .now() + 2.0)
            let partialStdout = String(decoding: stdoutLock.withLock { $0 }, as: UTF8.self)
            let partialStderr = String(decoding: stderrLock.withLock { $0 }, as: UTF8.self)
            throw RackError.ioError(
                path: binaryURL.path,
                detail:
                    "CLI command [\(arguments.joined(separator: " "))] timed out after \(timeoutSeconds)s. "
                    + "stdout=\(partialStdout.prefix(200)) stderr=\(partialStderr.prefix(400))"
            )
        }

        process.waitUntilExit()
        if ioGroup.wait(timeout: .now() + 5.0) == .timedOut {
            let partialStdout = String(decoding: stdoutLock.withLock { $0 }, as: UTF8.self)
            let partialStderr = String(decoding: stderrLock.withLock { $0 }, as: UTF8.self)
            throw RackError.ioError(
                path: binaryURL.path,
                detail:
                    "CLI command [\(arguments.joined(separator: " "))] exited (\(process.terminationStatus)) "
                    + "but stdout/stderr pipes did not close within 5s. "
                    + "stdout=\(partialStdout.prefix(200)) stderr=\(partialStderr.prefix(400))"
            )
        }

        return CLIRunResult(
            exitCode: process.terminationStatus,
            stdout: stdoutLock.withLock { $0 },
            stderr: stderrLock.withLock { $0 }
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
        try catalogStore.vfoxSnapshots.replaceInstalledSDKs([
            VfoxInstalledSDKRecord(
                sdk: "nodejs",
                version: "22.14.0",
                scope: "global",
                path: paths.vfoxConfigRootDirURL.appendingPathComponent("cache/nodejs/v-22.14.0").path
            )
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

        // Write fixed `~/.vfox/config.yaml` with `proxy.enable: true` for pure-Swift disk read.
        try FileManager.default.createDirectory(
            at: paths.vfoxConfigFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "proxy:\n  enable: true\n  url: http://127.0.0.1:7890\n"
            .write(to: paths.vfoxConfigFileURL, atomically: true, encoding: .utf8)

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
        try installFakeEngineBinaries(paths: paths, stateStore: stateStore)
        return paths
    }

    static func installFakeEngineBinaries(paths: AppPaths, stateStore: StateStore? = nil) throws {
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

        // Create fake installed vfox plugin directory for `nodejs` with verified provenance.
        let nodePluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        try FileManager.default.createDirectory(at: nodePluginDir, withIntermediateDirectories: true)
        let provenanceStore: any VfoxProvenanceStoring
        if let stateStore {
            provenanceStore = stateStore.vfoxProvenance
        } else if FileManager.default.fileExists(atPath: paths.stateDBURL.path) {
            let manager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? manager.closeAll() }
            let verifier = VfoxProvenanceVerifier(
                paths: paths, store: StateStore(databaseManager: manager).vfoxProvenance)
            _ = try verifier.trustInstalledPlugin(
                plugin: "nodejs", sourceKind: .official, pluginDirectory: nodePluginDir)
            return
        } else {
            provenanceStore = FileVfoxProvenanceStore(
                storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json", isDirectory: false)
            )
        }
        let verifier = VfoxProvenanceVerifier(paths: paths, store: provenanceStore)
        _ = try verifier.trustInstalledPlugin(plugin: "nodejs", sourceKind: .official, pluginDirectory: nodePluginDir)
    }

    static func parseJSONObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dict = object as? [String: Any] else {
            throw RackError.jsonDecodeFailed(source: "test", detail: "Expected top-level JSON object.")
        }
        return dict
    }
}

/// Thread-safe line-buffered stream fed concurrently by a background reader thread,
/// supporting bounded deadlines and preserving unread buffered bytes for final purity assertions.
private final class StdoutStreamBuffer: Sendable {
    private struct State {
        var buffer = Data()
        var eof = false
    }

    enum LineReadResult: Sendable {
        case line(Data)
        case eof(trailing: Data)
        case timedOut(buffered: Data)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let wakeup = DispatchSemaphore(value: 0)

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        state.withLock { $0.buffer.append(chunk) }
        wakeup.signal()
    }

    func markEOF() {
        state.withLock { $0.eof = true }
        wakeup.signal()
    }

    func readNextLine(timeoutSeconds: TimeInterval) -> LineReadResult {
        let newline: UInt8 = 0x0A
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            enum Step {
                case line(Data)
                case eof(Data)
                case wait
            }
            let step = state.withLock { s -> Step in
                if let newlineIndex = s.buffer.firstIndex(of: newline) {
                    let line = Data(s.buffer[..<newlineIndex])
                    s.buffer = Data(s.buffer[s.buffer.index(after: newlineIndex)...])
                    return .line(line)
                }
                if s.eof {
                    let trailing = s.buffer
                    s.buffer.removeAll(keepingCapacity: false)
                    return .eof(trailing)
                }
                return .wait
            }
            switch step {
            case .line(let line):
                return .line(line)
            case .eof(let trailing):
                return .eof(trailing: trailing)
            case .wait:
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    let snapshot = state.withLock { $0.buffer }
                    return .timedOut(buffered: snapshot)
                }
                _ = wakeup.wait(timeout: .now() + remaining)
            }
        }
    }

    /// Waits up to `timeoutSeconds` for EOF and returns all unread bytes (both previously buffered
    /// bytes and any trailing bytes delivered before EOF).
    func drainRemaining(timeoutSeconds: TimeInterval) -> (data: Data, reachedEOF: Bool) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            let (isEOF, trailing) = state.withLock { s -> (Bool, Data) in
                if s.eof {
                    let remaining = s.buffer
                    s.buffer.removeAll(keepingCapacity: false)
                    return (true, remaining)
                }
                return (false, Data())
            }
            if isEOF {
                return (trailing, true)
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                let partial = state.withLock { s -> Data in
                    let buffered = s.buffer
                    s.buffer.removeAll(keepingCapacity: false)
                    return buffered
                }
                return (partial, false)
            }
            _ = wakeup.wait(timeout: .now() + remaining)
        }
    }
}

/// Interactive line-delimited JSON-RPC 2.0 client talking to a spawned `cmdrack mcp-server` process
/// with concurrent stdout/stderr draining and bounded request/shutdown deadlines.
private final class MCPStdioSession {
    private let process: Process
    private let stdinHandle: FileHandle
    private let exitGroup: DispatchGroup
    private let stdoutStream = StdoutStreamBuffer()
    private let stderrLock = OSAllocatedUnfairLock(initialState: Data())
    private let stderrGroup = DispatchGroup()
    private(set) var rawStdoutLines: [Data] = []
    private var isClosed = false

    init(
        root: URL,
        extraEnv: [String: String] = [:],
        executableURL: URL? = nil,
        arguments: [String] = ["mcp-server"]
    ) throws {
        let binaryURL = try executableURL ?? CLITestHarness.locateCmdRackBinary()
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = arguments
        process.environment = CLITestHarness.isolatedEnvironment(root: root, extra: extraEnv)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exitGroup = DispatchGroup()
        exitGroup.enter()
        process.terminationHandler = { _ in
            exitGroup.leave()
        }

        do {
            try process.run()
        } catch {
            exitGroup.leave()
            throw error
        }

        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.exitGroup = exitGroup

        // Drain stdout concurrently into `stdoutStream` so line reads support bounded deadlines
        // and unread buffered bytes are preserved for final stdout purity checks.
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stream = self.stdoutStream
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let chunk = stdoutHandle.availableData
                if chunk.isEmpty {
                    stream.markEOF()
                    break
                }
                stream.append(chunk)
            }
        }

        // Drain stderr concurrently while the child runs so verbose warnings never fill the pipe buffer.
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrBuffer = self.stderrLock
        let stderrDone = self.stderrGroup
        stderrDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { stderrDone.leave() }
            while true {
                let chunk = stderrHandle.availableData
                if chunk.isEmpty { break }
                stderrBuffer.withLock { $0.append(chunk) }
            }
        }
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

    func sendRequest(
        id: Int,
        method: String,
        params: [String: Any] = [:],
        timeoutSeconds: TimeInterval = CLITestHarness.defaultMCPRequestTimeoutSeconds
    ) throws -> (rawLine: Data, json: [String: Any]) {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        try writeJSONLine(payload)

        switch stdoutStream.readNextLine(timeoutSeconds: timeoutSeconds) {
        case .line(let line):
            rawStdoutLines.append(line)
            let json = try CLITestHarness.parseJSONObject(line)
            return (line, json)
        case .eof(let trailing):
            abortAndReap()
            let stderrText = String(decoding: stderrLock.withLock { $0 }, as: UTF8.self)
            let trailingText = String(decoding: trailing, as: UTF8.self)
            throw RackError.ioError(
                path: "mcp-stdout",
                detail:
                    "Unexpected EOF waiting for response to \(method) (id=\(id)). "
                    + "trailingStdout=\(trailingText.prefix(200)) stderr=\(stderrText.prefix(400))"
            )
        case .timedOut(let buffered):
            abortAndReap()
            let stderrText = String(decoding: stderrLock.withLock { $0 }, as: UTF8.self)
            let bufferedText = String(decoding: buffered, as: UTF8.self)
            throw RackError.ioError(
                path: "mcp-stdout",
                detail:
                    "Timed out after \(timeoutSeconds)s waiting for response to \(method) (id=\(id)). "
                    + "bufferedStdout=\(bufferedText.prefix(200)) stderr=\(stderrText.prefix(400))"
            )
        }
    }

    func initializeHandshake(
        timeoutSeconds: TimeInterval = CLITestHarness.defaultMCPRequestTimeoutSeconds
    ) throws -> [String: Any] {
        let (_, initResp) = try sendRequest(
            id: 1,
            method: "initialize",
            params: [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "cmdrack-test-client", "version": "1.0.0"],
            ],
            timeoutSeconds: timeoutSeconds
        )
        try sendNotification(method: "notifications/initialized")
        return initResp
    }

    @discardableResult
    func closeAndWait(
        timeoutSeconds: TimeInterval = CLITestHarness.defaultMCPCloseTimeoutSeconds
    ) throws -> (exitCode: Int32, remainingStdout: Data, stderr: Data) {
        if !isClosed {
            isClosed = true
            try? stdinHandle.close()
        }

        if exitGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            CLITestHarness.terminateAndReap(process, exitGroup: exitGroup)
            let (remainingStdout, _) = stdoutStream.drainRemaining(timeoutSeconds: 2.0)
            _ = stderrGroup.wait(timeout: .now() + 2.0)
            let stderrText = String(decoding: stderrLock.withLock { $0 }, as: UTF8.self)
            let stdoutText = String(decoding: remainingStdout, as: UTF8.self)
            throw RackError.ioError(
                path: "mcp-server",
                detail:
                    "MCP server did not exit within \(timeoutSeconds)s after closing stdin. "
                    + "remainingStdout=\(stdoutText.prefix(200)) stderr=\(stderrText.prefix(400))"
            )
        }

        process.waitUntilExit()
        let (remainingStdout, stdoutReachedEOF) = stdoutStream.drainRemaining(timeoutSeconds: 3.0)
        let stderrReachedEOF = stderrGroup.wait(timeout: .now() + 3.0) == .success
        let stderrData = stderrLock.withLock { $0 }

        if !stdoutReachedEOF || !stderrReachedEOF {
            let stderrText = String(decoding: stderrData, as: UTF8.self)
            throw RackError.ioError(
                path: "mcp-server",
                detail:
                    "MCP server exited (\(process.terminationStatus)) but pipes did not reach EOF "
                    + "(stdoutEOF=\(stdoutReachedEOF), stderrEOF=\(stderrReachedEOF)). "
                    + "stderr=\(stderrText.prefix(400))"
            )
        }

        return (process.terminationStatus, remainingStdout, stderrData)
    }

    deinit {
        if !isClosed {
            try? stdinHandle.close()
        }
        if process.isRunning {
            CLITestHarness.terminateAndReap(process, exitGroup: exitGroup)
        }
    }

    private func abortAndReap() {
        if !isClosed {
            isClosed = true
            try? stdinHandle.close()
        }
        CLITestHarness.terminateAndReap(process, exitGroup: exitGroup)
        _ = stderrGroup.wait(timeout: .now() + 2.0)
    }

    private func writeJSONLine(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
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
        #expect(homebrew["version"] == nil)

        let vfox = try #require(data["vfox"] as? [String: Any])
        #expect(vfox["installed"] as? Bool == true)
        #expect(vfox["version"] == nil)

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

        // Now install only fake `brew` (still no catalog.db) and verify zero-subprocess degradation.
        let paths = AppPaths.isolated(root: root)
        try CLITestHarness.installFakeEngineBinaries(paths: paths)
        let fallbackResult = try CLITestHarness.runCLI(arguments: ["search", "jq", "--json"], root: root)
        #expect(fallbackResult.exitCode == CLIExitCode.success.rawValue)
        let fbJSON = try CLITestHarness.parseJSONObject(fallbackResult.stdout)
        #expect(fbJSON["ok"] as? Bool == true)
        #expect(fbJSON["catalog_ready"] as? Bool == false)
        #expect(fbJSON["degraded"] as? Bool == true)
        #expect(fbJSON["stale"] as? Bool == true)
        let fbData = try #require(fbJSON["data"] as? [String: Any])
        let fbItems = try #require(fbData["items"] as? [[String: Any]])
        #expect(fbItems.isEmpty)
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
        #expect(
            consumed.operations[0]
                == PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula)
        )
        #expect(
            consumed.operations[1]
                == PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22")
        )
        #expect(
            consumed.operations[2]
                == PlanOperation(engine: .brew, action: .install, target: "coteditor", packageKind: .cask)
        )

        // 1b. Ambiguous formula+cask token keeps packageKind == nil for install, and uses installed kind for upgrade/uninstall.
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let existingFormulae = try catalogStore.search(query: "", kind: .formula, limit: 100).map(\.record)
        let existingCasks = try catalogStore.search(query: "", kind: .cask, limit: 100).map(\.record)
        _ = try catalogStore.replaceBrewCatalog(
            kind: .formula,
            records: existingFormulae + [
                BrewCatalogRecord(kind: .formula, token: "dualpkg", desc: "Formula dualpkg", version: "1.0"),
                BrewCatalogRecord(kind: .formula, token: "bothinstalled", desc: "Formula both", version: "1.0"),
            ]
        )
        _ = try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: existingCasks + [
                BrewCatalogRecord(kind: .cask, token: "dualpkg", desc: "Cask dualpkg", version: "1.0"),
                BrewCatalogRecord(kind: .cask, token: "bothinstalled", desc: "Cask both", version: "1.0"),
            ]
        )
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(kind: .formula, token: "jq", tap: "homebrew/core", installedVersion: "1.7.1"),
            InstalledInventoryRecord(
                kind: .cask, token: "coteditor", tap: "homebrew/cask", installedVersion: "5.1.0"
            ),
            InstalledInventoryRecord(
                kind: .cask, token: "dualpkg", tap: "homebrew/cask", installedVersion: "1.0"
            ),
            InstalledInventoryRecord(
                kind: .formula, token: "bothinstalled", tap: "homebrew/core", installedVersion: "1.0"
            ),
            InstalledInventoryRecord(
                kind: .cask, token: "bothinstalled", tap: "homebrew/cask", installedVersion: "1.0"
            ),
        ])
        try dbManager.closeAll()

        let ambiguousInstall = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "install", "--target", "dualpkg", "--json"],
            root: root
        )
        #expect(ambiguousInstall.exitCode == CLIExitCode.success.rawValue)
        let ambInstallID = try #require(
            (try CLITestHarness.parseJSONObject(ambiguousInstall.stdout)["data"] as? [String: Any])?["plan_id"]
                as? String
        )
        let ambInstallPlan = try planStore.consume(planID: ambInstallID)
        #expect(ambInstallPlan.operations == [PlanOperation(engine: .brew, action: .install, target: "dualpkg")])

        let uninstallDisambiguated = try CLITestHarness.runCLI(
            arguments: [
                "plan", "--action", "uninstall", "--target", "dualpkg", "jq", "bothinstalled", "--json",
            ],
            root: root
        )
        #expect(uninstallDisambiguated.exitCode == CLIExitCode.success.rawValue)
        let uninstID = try #require(
            (try CLITestHarness.parseJSONObject(uninstallDisambiguated.stdout)["data"] as? [String: Any])?["plan_id"]
                as? String
        )
        let uninstPlan = try planStore.consume(planID: uninstID)
        #expect(
            uninstPlan.operations == [
                PlanOperation(engine: .brew, action: .uninstall, target: "dualpkg", packageKind: .cask),
                PlanOperation(engine: .brew, action: .uninstall, target: "jq", packageKind: .formula),
                PlanOperation(engine: .brew, action: .uninstall, target: "bothinstalled", packageKind: nil),
            ]
        )

        // 2. switch-sdk plan with --version and --project (including spaces & single quotes).
        let quotedProjectDir = root.appendingPathComponent("proj 'demo' dir", isDirectory: true)
        let switchResult = try CLITestHarness.runCLI(
            arguments: [
                "plan", "--action", "switch-sdk", "--target", "python",
                "--version", "3.13.2", "--project", quotedProjectDir.path,
            ],
            root: root
        )
        #expect(switchResult.exitCode == CLIExitCode.success.rawValue)
        #expect(switchResult.stdoutString.contains("cmdrack://review-plan/"))
        let expectedSwitchCLI =
            "cd \(ShellConfigStore.posixSingleQuoted(quotedProjectDir.path)) && vfox use -p python@3.13.2"
        #expect(switchResult.stdoutString.contains(expectedSwitchCLI))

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

        // Corrupt catalog.db bytes -> graceful degradation (catalog_ready=false, degraded=true, stale=true).
        try Data("not-a-sqlite-database".utf8).write(to: paths.catalogDBURL)
        for cmd in [
            ["status", "--json"], ["search", "jq", "--json"],
            ["plan", "--action", "install", "--target", "jq", "--json"],
        ] {
            let corruptRes = try CLITestHarness.runCLI(arguments: cmd, root: root)
            #expect(corruptRes.exitCode == CLIExitCode.success.rawValue)
            let okJSON = try CLITestHarness.parseJSONObject(corruptRes.stdout)
            #expect(okJSON["ok"] as? Bool == true)
            #expect(okJSON["catalog_ready"] as? Bool == false)
            #expect(okJSON["degraded"] as? Bool == true)
            #expect(okJSON["stale"] as? Bool == true)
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
                #expect(annotations["openWorldHint"] as? Bool == false)
            } else {
                #expect(annotations["readOnlyHint"] as? Bool == true)
                #expect(annotations["destructiveHint"] as? Bool == false)
                #expect(annotations["idempotentHint"] as? Bool == true)
                #expect(annotations["openWorldHint"] as? Bool == false)
            }
        }

        // resources/list must be rejected (0 Resources advertised or registered).
        let (_, resourcesResp) = try session.sendRequest(id: 3, method: "resources/list")
        let rpcError = try #require(resourcesResp["error"] as? [String: Any])
        #expect(rpcError["code"] as? Int == -32601)

        let outcome = try session.closeAndWait()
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

        let outcome = try session.closeAndWait()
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

        let outcome = try session.closeAndWait()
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

        // Corrupt catalog.db mid-session -> graceful degradation with catalog_ready=false, degraded=true, stale=true.
        try Data("corrupted-sqlite-bytes".utf8).write(to: paths.catalogDBURL)
        let (_, corruptResp) = try session.sendRequest(
            id: 53,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": [:]]
        )
        let corruptEnvelope = try extractToolEnvelope(from: corruptResp, expectError: false)
        #expect(corruptEnvelope["ok"] as? Bool == true)
        #expect(corruptEnvelope["catalog_ready"] as? Bool == false)
        #expect(corruptEnvelope["degraded"] as? Bool == true)
        #expect(corruptEnvelope["stale"] as? Bool == true)

        let outcome = try session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)
    }

    // MARK: - CodeRabbit PR #8 Regression Tests

    @Test("CMDRACK_TEST_ROOT strips host HOMEBREW_PREFIX overrides while honoring overrides inside test root")
    func isolatedRootStripsHostPrefixAndHonorsInRootPrefix() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-isolated-env")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Inherited host prefix / XDG / VFOX / ZDOTDIR / CASK_OPTS pointing outside root must be ignored.
        let hostOverrideResult = try CLITestHarness.runCLI(
            arguments: ["status", "--json"],
            root: root,
            extraEnv: [
                "HOMEBREW_PREFIX": "/opt/homebrew",
                "HOMEBREW_CELLAR": "/opt/homebrew/Cellar",
                "HOMEBREW_REPOSITORY": "/opt/homebrew",
                "XDG_CONFIG_HOME": "/etc",
                "HOMEBREW_XDG_CONFIG_HOME": "/etc",
                "VFOX_HOME": "/opt/vfox",
                "ZDOTDIR": "/etc",
                "HOMEBREW_CASK_OPTS": "--appdir=/Applications",
            ]
        )
        #expect(hostOverrideResult.exitCode == CLIExitCode.success.rawValue)
        let hostJSON = try CLITestHarness.parseJSONObject(hostOverrideResult.stdout)
        let hostData = try #require(hostJSON["data"] as? [String: Any])
        let hostBrew = try #require(hostData["homebrew"] as? [String: Any])
        #expect(hostBrew["status"] as? String == HomebrewProbeStatus.notInstalled.rawValue)

        // 2. Custom HOMEBREW_PREFIX located inside test root MUST be honored.
        let customPrefix = root.appendingPathComponent("custom-homebrew", isDirectory: true)
        let customPaths = AppPaths.isolated(
            root: root,
            environment: ["HOMEBREW_PREFIX": customPrefix.path]
        )
        try CLITestHarness.installFakeEngineBinaries(paths: customPaths)

        let inRootResult = try CLITestHarness.runCLI(
            arguments: ["status", "--json"],
            root: root,
            extraEnv: ["HOMEBREW_PREFIX": customPrefix.path]
        )
        #expect(inRootResult.exitCode == CLIExitCode.success.rawValue)
        let inRootJSON = try CLITestHarness.parseJSONObject(inRootResult.stdout)
        let inRootData = try #require(inRootJSON["data"] as? [String: Any])
        let inRootBrew = try #require(inRootData["homebrew"] as? [String: Any])
        #expect(inRootBrew["status"] as? String == HomebrewProbeStatus.ready.rawValue)
        #expect(inRootBrew["version"] == nil)
    }

    @Test(
        "human stderr sanitizes control chars/secrets and oversized combining-mark error preserves CLIResponseEnvelope")
    func stderrSanitizationAndOversizedErrorEnvelope() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-err-safety")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Human-readable stderr error strips ANSI, BEL, bidi, embedded newlines, and redacts secrets.
        let taintedAction = "bad\u{1B}[31m\u{0007}\u{202E}\ninjected ghp_StderrSecret123456"
        let humanErr = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", taintedAction, "--target", "jq"],
            root: root
        )
        #expect(humanErr.exitCode == CLIExitCode.validationError.rawValue)
        #expect(!humanErr.stderrString.contains("ghp_StderrSecret123456"))
        #expect(!humanErr.stderrString.contains("\u{1B}"))
        #expect(!humanErr.stderrString.contains("\u{0007}"))
        #expect(!humanErr.stderrString.contains("\u{202E}"))
        let stderrLines = humanErr.stderrString.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(stderrLines.count == 2)
        #expect(stderrLines[0].hasPrefix("error [invalid_action]: "))
        #expect(stderrLines[1].hasPrefix("hint: "))

        // 2. Oversized combining-mark flood on rejected --action preserves full valid CLIResponseEnvelope.
        let combiningFlood = "a" + String(repeating: "\u{0301}", count: 5_000)
        let oversizedErr = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", combiningFlood, "--target", "jq", "--json"],
            root: root
        )
        #expect(oversizedErr.exitCode == CLIExitCode.validationError.rawValue)
        #expect(oversizedErr.stdout.count <= CLITestHarness.maxEnvelopeBytes)
        let errJSON = try CLITestHarness.parseJSONObject(oversizedErr.stdout)
        #expect(errJSON["ok"] as? Bool == false)
        #expect(errJSON["truncated"] as? Bool == true)
        #expect((errJSON["correlation_id"] as? String)?.isEmpty == false)
        #expect(errJSON["stale"] as? Bool != nil)
        #expect(errJSON["catalog_ready"] as? Bool != nil)
        #expect(errJSON["degraded"] as? Bool != nil)
        let errObj = try #require(errJSON["error"] as? [String: Any])
        #expect(errObj["code"] as? String == "invalid_action")
        #expect((errObj["message"] as? String)?.isEmpty == false)
    }

    @Test("search reports accurate total_matched/truncated under limit=1 and redacts echoed queries")
    func searchLimitedTruncationAndRedactedEcho() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "cli-search-reg")
        defer { try? FileManager.default.removeItem(at: root) }

        let extraRecords = [
            BrewCatalogRecord(
                kind: .formula,
                token: "jq-extra",
                fullName: "jq-extra",
                displayName: "jq-extra",
                desc: "Extra JSON query helper.",
                version: "1.0.0",
                tap: "homebrew/core"
            )
        ]
        let paths = try CLITestHarness.createPopulatedFixture(root: root, extraBrewRecords: extraRecords)

        // 1. CLI search with --limit 1 against 2 matching rows reports total_matched >= 2 and truncated == true.
        let limitedCLI = try CLITestHarness.runCLI(
            arguments: ["search", "jq", "--limit", "1", "--json"],
            root: root
        )
        #expect(limitedCLI.exitCode == CLIExitCode.success.rawValue)
        let limitedJSON = try CLITestHarness.parseJSONObject(limitedCLI.stdout)
        #expect(limitedJSON["truncated"] as? Bool == true)
        let limitedData = try #require(limitedJSON["data"] as? [String: Any])
        let limitedItems = try #require(limitedData["items"] as? [[String: Any]])
        #expect(limitedItems.count == 1)
        #expect((limitedData["total_matched"] as? Int ?? 0) >= 2)

        // 2. CLI search redacts secrets echoed in data.query.
        let secretQuery = "https://alice:s3cr3t@proxy.local ghp_QuerySecret987654"
        let secretSearch = try CLITestHarness.runCLI(
            arguments: ["search", secretQuery, "--json"],
            root: root
        )
        #expect(secretSearch.exitCode == CLIExitCode.success.rawValue)
        #expect(!secretSearch.stdoutString.contains("s3cr3t"))
        #expect(!secretSearch.stdoutString.contains("ghp_QuerySecret987654"))
        let secretJSON = try CLITestHarness.parseJSONObject(secretSearch.stdout)
        let secretData = try #require(secretJSON["data"] as? [String: Any])
        let echoedQuery = try #require(secretData["query"] as? String)
        #expect(echoedQuery.contains("[REDACTED]"))
        #expect(echoedQuery.contains("***:***@"))

        // 3. Cold-start zero-subprocess BrewReceiptScanner fallback with --limit 1 reports truncated == true.
        let coldRoot = try CLITestHarness.makeIsolatedRoot(prefix: "cli-search-cold-limit")
        defer { try? FileManager.default.removeItem(at: coldRoot) }
        let coldPaths = AppPaths.isolated(root: coldRoot)
        try CLITestHarness.installFakeEngineBinaries(paths: coldPaths)
        for pkg in ["jq", "jq-extra", "jq-util"] {
            let keg = coldPaths.homebrewCellarURL
                .appendingPathComponent(pkg, isDirectory: true)
                .appendingPathComponent("1.0.0", isDirectory: true)
            try FileManager.default.createDirectory(at: keg, withIntermediateDirectories: true)
            try Data(#"{"source":{"tap":"homebrew/core"},"installed_on_request":true}"#.utf8)
                .write(to: keg.appendingPathComponent("INSTALL_RECEIPT.json"))
        }
        let coldLimited = try CLITestHarness.runCLI(
            arguments: ["search", "jq", "--limit", "1", "--json"],
            root: coldRoot
        )
        #expect(coldLimited.exitCode == CLIExitCode.success.rawValue)
        let coldJSON = try CLITestHarness.parseJSONObject(coldLimited.stdout)
        #expect(coldJSON["truncated"] as? Bool == true)
        #expect(coldJSON["catalog_ready"] as? Bool == false)
        #expect(coldJSON["degraded"] as? Bool == true)
        #expect(coldJSON["stale"] as? Bool == true)
        let coldData = try #require(coldJSON["data"] as? [String: Any])
        #expect((coldData["items"] as? [[String: Any]])?.count == 1)
        #expect(coldData["total_matched"] as? Int == 3)

        // 4. MCP search also reports truncated == true under limit=1 and redacts echoed query + mcp.jsonl.
        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()
        let (_, mcpLimitedResp) = try session.sendRequest(
            id: 60,
            method: "tools/call",
            params: ["name": "rack_search_and_classify", "arguments": ["query": "node", "limit": 1]]
        )
        let mcpLimited = try extractToolEnvelope(from: mcpLimitedResp, expectError: false)
        #expect(mcpLimited["truncated"] as? Bool == true)
        let mcpLimitedData = try #require(mcpLimited["data"] as? [String: Any])
        #expect((mcpLimitedData["items"] as? [[String: Any]])?.count == 1)
        #expect((mcpLimitedData["total_matched"] as? Int ?? 0) >= 2)

        let (_, mcpSecretResp) = try session.sendRequest(
            id: 61,
            method: "tools/call",
            params: ["name": "rack_search_and_classify", "arguments": ["query": "ghp_MCPSearchSecret321"]]
        )
        let mcpSecret = try extractToolEnvelope(from: mcpSecretResp, expectError: false)
        let mcpSecretQuery = try #require((mcpSecret["data"] as? [String: Any])?["query"] as? String)
        #expect(!mcpSecretQuery.contains("ghp_MCPSearchSecret321"))
        #expect(mcpSecretQuery.contains("[REDACTED]"))

        let outcome = try session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)
        let rawAudit = try String(contentsOf: paths.mcpLogFileURL, encoding: .utf8)
        #expect(!rawAudit.contains("ghp_MCPSearchSecret321"))
    }

    @Test(
        "rack_inventory matches pre-truncation alias paths, redacts filters, degrades partial DBs, caps SDK versions, and always advances pages"
    )
    func inventoryRegressionFixes() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-inv-reg")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try CLITestHarness.createPopulatedFixture(root: root)

        // Add:
        // (a) an alias whose targetPath exceeds 200 chars with a unique suffix past char 200 (#6)
        // (b) a huge fake `vfox` returning 250 installed versions for `nodejs` (#9a)
        let deepPath =
            "/Applications/" + String(repeating: "nested-folder/", count: 16) + "UniqueDeepSuffixBeyond200.app"
        #expect(deepPath.count > 220)
        do {
            let dbManager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? dbManager.closeAll() }
            let stateStore = StateStore(databaseManager: dbManager)
            try stateStore.upsertLaunchAlias(
                LaunchAlias(
                    alias: "deepapp",
                    targetPath: deepPath,
                    bundleID: "com.example.deep",
                    caskToken: nil,
                    origin: .manual,
                    enabled: true,
                    syncTerminalFunc: true
                )
            )
        }

        var manyVersionLines = ["├─┬nodejs"]
        for minor in 0..<250 {
            let branch = minor == 249 ? "│ └──" : "│ ├──"
            manyVersionLines.append("\(branch)22.\(minor).0-canary.20261213")
        }
        let manyVersionsOutput = manyVersionLines.joined(separator: "\n")
        let fakeVfoxManyVersions = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              echo "vfox version 1.1.1"
              exit 0
            fi
            if [ "$1" = "current" ] && [ "$2" = "--json" ]; then
              echo '{"sdks":[{"sdk":"nodejs","required":"22.0.0-canary.20261213","scope":"global","installed":true,"active":"22.0.0-canary.20261213"}]}'
              exit 0
            fi
            if [ "$1" = "ls" ]; then
              cat <<'EOF'
            \(manyVersionsOutput)
            EOF
              exit 0
            fi
            exit 0
            """
        try fakeVfoxManyVersions.write(to: paths.vfoxExecutableURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: paths.vfoxExecutableURL.path)
        do {
            let dbManager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? dbManager.closeAll() }
            let sdkRecords = (0..<250).map { minor in
                VfoxInstalledSDKRecord(
                    sdk: "nodejs",
                    version: "22.\(minor).0-canary.20261213",
                    scope: minor == 0 ? "global" : nil,
                    path: paths.vfoxConfigRootDirURL
                        .appendingPathComponent("cache/nodejs/v-22.\(minor).0-canary.20261213").path
                )
            }
            try CatalogStore(databaseManager: dbManager).vfoxSnapshots.replaceInstalledSDKs(sdkRecords)
        }

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        // 1. #6: Alias filter matches suffix beyond char 200, while output target_path stays <= 200 chars.
        let (_, deepResp) = try session.sendRequest(
            id: 70,
            method: "tools/call",
            params: [
                "name": "rack_inventory",
                "arguments": ["scope": "aliases", "filter": "UniqueDeepSuffixBeyond200"],
            ]
        )
        let deepEnvelope = try extractToolEnvelope(from: deepResp, expectError: false)
        let deepItems = try #require((deepEnvelope["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(deepItems.count == 1)
        #expect(deepItems[0]["name"] as? String == "deepapp")
        let truncatedPath = try #require(deepItems[0]["target_path"] as? String)
        #expect(truncatedPath.count <= 200)

        // 2. #8: Echoed filter redacts credentials without breaking request handling.
        let (_, secretFilterResp) = try session.sendRequest(
            id: 71,
            method: "tools/call",
            params: [
                "name": "rack_inventory",
                "arguments": ["scope": "all", "filter": "ghp_FilterSecret654321"],
            ]
        )
        let secretFilterEnvelope = try extractToolEnvelope(from: secretFilterResp, expectError: false)
        let echoedFilter = try #require((secretFilterEnvelope["data"] as? [String: Any])?["filter"] as? String)
        #expect(!echoedFilter.contains("ghp_FilterSecret654321"))
        #expect(echoedFilter.contains("[REDACTED]"))

        // 3. #9a: SDK with 250 installed versions is capped cleanly to 20 with truncation metadata & <= 8 KB envelope.
        let (_, vfoxResp) = try session.sendRequest(
            id: 72,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "vfox"]]
        )
        let vfoxEnvelope = try extractToolEnvelope(from: vfoxResp, expectError: false)
        #expect(vfoxEnvelope["truncated"] as? Bool == true)
        let vfoxItems = try #require((vfoxEnvelope["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(vfoxItems.count == 1)
        let versions = try #require(vfoxItems[0]["installed_versions"] as? [String])
        #expect(versions.count == 20)
        #expect(vfoxItems[0]["installed_versions_truncated"] as? Bool == true)
        #expect(vfoxItems[0]["installed_versions_total_count"] as? Int == 250)

        // 4. #9b: Oversized first alias (> 10 KB UTF-8 via combining marks) compacts first item so pagination advances.
        let floodPath = "/Applications/a" + String(repeating: "\u{0301}", count: 5_000) + ".app"
        do {
            let dbManager = try DatabaseManager(paths: paths, readonly: false)
            defer { try? dbManager.closeAll() }
            let stateStore = StateStore(databaseManager: dbManager)
            try stateStore.upsertLaunchAlias(
                LaunchAlias(
                    alias: "000-oversized-first",
                    targetPath: floodPath,
                    bundleID: "com.example.flood",
                    caskToken: nil,
                    origin: .manual,
                    enabled: true,
                    syncTerminalFunc: true
                )
            )
        }
        let (_, floodPage0Resp) = try session.sendRequest(
            id: 73,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "aliases", "limit": 10, "offset": 0]]
        )
        let floodPage0 = try extractToolEnvelope(from: floodPage0Resp, expectError: false)
        #expect(floodPage0["truncated"] as? Bool == true)
        let floodPage0Data = try #require(floodPage0["data"] as? [String: Any])
        let floodPage0Items = try #require(floodPage0Data["items"] as? [[String: Any]])
        #expect(floodPage0Items.count == 1)
        #expect(floodPage0Items[0]["name"] as? String == "000-oversized-first")
        #expect(floodPage0Data["has_more"] as? Bool == true)

        let (_, floodPage1Resp) = try session.sendRequest(
            id: 74,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "aliases", "limit": 10, "offset": 1]]
        )
        let floodPage1 = try extractToolEnvelope(from: floodPage1Resp, expectError: false)
        let floodPage1Items = try #require((floodPage1["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(!floodPage1Items.isEmpty)
        #expect(floodPage1Items.allSatisfy { ($0["name"] as? String) != "000-oversized-first" })

        // 5. #10: MCP switch_sdk plan emits POSIX-single-quoted `cd <project> && vfox use -p ...`.
        let quotedDir = root.appendingPathComponent("team 'alpha' app", isDirectory: true)
        let (_, switchResp) = try session.sendRequest(
            id: 75,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "switch_sdk",
                    "targets": ["python"],
                    "version": "3.13.2",
                    "project_path": quotedDir.path,
                ],
            ]
        )
        let switchEnvelope = try extractToolEnvelope(from: switchResp, expectError: false)
        let suggestedCommands = try #require(
            (switchEnvelope["data"] as? [String: Any])?["suggested_cli_commands"] as? [String]
        )
        #expect(
            suggestedCommands == [
                "cd \(ShellConfigStore.posixSingleQuoted(quotedDir.path)) && vfox use -p python@3.13.2"
            ]
        )

        let outcome = try session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)

        // 6. #7: `.all` scope sets degraded=true whenever EITHER state.db or catalog.db is missing.
        let catalogOnlyRoot = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-inv-cat-only")
        defer { try? FileManager.default.removeItem(at: catalogOnlyRoot) }
        let catalogOnlyPaths = try CLITestHarness.createPopulatedFixture(root: catalogOnlyRoot)
        try FileManager.default.removeItem(at: catalogOnlyPaths.stateDBURL)

        let catSession = try MCPStdioSession(root: catalogOnlyRoot)
        _ = try catSession.initializeHandshake()
        let (_, catOnlyResp) = try catSession.sendRequest(
            id: 76,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "all"]]
        )
        let catOnlyEnvelope = try extractToolEnvelope(from: catOnlyResp, expectError: false)
        #expect(catOnlyEnvelope["ok"] as? Bool == true)
        #expect(catOnlyEnvelope["degraded"] as? Bool == true)
        let catOutcome = try catSession.closeAndWait()
        #expect(catOutcome.exitCode == 0)

        let stateOnlyRoot = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-inv-state-only")
        defer { try? FileManager.default.removeItem(at: stateOnlyRoot) }
        let stateOnlyPaths = try CLITestHarness.createPopulatedFixture(root: stateOnlyRoot)
        try FileManager.default.removeItem(at: stateOnlyPaths.catalogDBURL)

        let stateSession = try MCPStdioSession(root: stateOnlyRoot)
        _ = try stateSession.initializeHandshake()
        let (_, stateOnlyResp) = try stateSession.sendRequest(
            id: 77,
            method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "all"]]
        )
        let stateOnlyEnvelope = try extractToolEnvelope(from: stateOnlyResp, expectError: false)
        #expect(stateOnlyEnvelope["ok"] as? Bool == true)
        #expect(stateOnlyEnvelope["degraded"] as? Bool == true)
        let stateOutcome = try stateSession.closeAndWait()
        #expect(stateOutcome.exitCode == 0)
    }

    @Test("MCP surfaces mcp.jsonl audit write failure on stderr while keeping tool result & stdout pure")
    func mcpAuditWriteFailureSurfacesOnStderr() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-audit-warn")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        try FileManager.default.createDirectory(at: paths.logsDirURL, withIntermediateDirectories: true)
        let decoyTarget = root.appendingPathComponent("decoy-audit.jsonl", isDirectory: false)
        try Data().write(to: decoyTarget)
        try FileManager.default.createSymbolicLink(at: paths.mcpLogFileURL, withDestinationURL: decoyTarget)

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        let (_, inspectResp) = try session.sendRequest(
            id: 80,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": [:]]
        )
        let envelope = try extractToolEnvelope(from: inspectResp, expectError: false)
        #expect(envelope["ok"] as? Bool == true)
        let correlationID = try #require(envelope["correlation_id"] as? String)

        let outcome = try session.closeAndWait()
        #expect(outcome.exitCode == 0)
        #expect(outcome.remainingStdout.isEmpty)

        let stderrText = String(decoding: outcome.stderr, as: UTF8.self)
        #expect(stderrText.contains(correlationID.lowercased()))
        #expect(stderrText.contains("config_symlink_detected"))
        for line in session.rawStdoutLines {
            let parsed = try CLITestHarness.parseJSONObject(line)
            #expect(parsed["jsonrpc"] as? String == "2.0")
        }
    }

    @Test(
        "test harness preserves unread stdout buffer, drains verbose stderr concurrently, and enforces bounded deadlines"
    )
    func testHarnessPurityBufferStderrDrainAndDeadlines() throws {
        // 1. #13: Verify StdoutStreamBuffer retains already-buffered trailing stdout bytes on drainRemaining.
        let buffer = StdoutStreamBuffer()
        buffer.append(Data("{\"jsonrpc\":\"2.0\"}\nextra-trailing-bytes".utf8))
        buffer.markEOF()
        if case .line(let firstLine) = buffer.readNextLine(timeoutSeconds: 1.0) {
            #expect(String(decoding: firstLine, as: UTF8.self) == #"{"jsonrpc":"2.0"}"#)
        } else {
            Issue.record("Expected first line from StdoutStreamBuffer")
        }
        let (trailing, reachedEOF) = buffer.drainRemaining(timeoutSeconds: 1.0)
        #expect(reachedEOF == true)
        #expect(String(decoding: trailing, as: UTF8.self) == "extra-trailing-bytes")

        // 2. #14a: Concurrent stderr drain prevents deadlock even when MCP server emits > 64 KB to stderr.
        let verboseRoot = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-stderr-drain")
        defer { try? FileManager.default.removeItem(at: verboseRoot) }
        let verbosePaths = AppPaths.isolated(root: verboseRoot)
        try FileManager.default.createDirectory(at: verbosePaths.logsDirURL, withIntermediateDirectories: true)
        let longRelativeTarget =
            Array(repeating: String(repeating: "d", count: 80), count: 8).joined(separator: "/") + "/audit.jsonl"
        try FileManager.default.createSymbolicLink(
            atPath: verbosePaths.mcpLogFileURL.path,
            withDestinationPath: longRelativeTarget
        )

        let verboseSession = try MCPStdioSession(root: verboseRoot)
        _ = try verboseSession.initializeHandshake()
        // Trigger ~90 KB of stderr audit-symlink warnings (> 64 KB macOS pipe buffer) to verify no deadlock.
        for reqID in 100..<210 {
            let (_, resp) = try verboseSession.sendRequest(
                id: reqID,
                method: "tools/call",
                params: ["name": "rack_inventory", "arguments": ["scope": "aliases"]]
            )
            #expect((try extractToolEnvelope(from: resp, expectError: false))["ok"] as? Bool == true)
        }
        let verboseOutcome = try verboseSession.closeAndWait()
        #expect(verboseOutcome.exitCode == 0)
        #expect(verboseOutcome.remainingStdout.isEmpty)
        #expect(verboseOutcome.stderr.count > 65_536)

        // 3. #14b: Bounded deadlines terminate & reap stalled CLI and MCP processes cleanly.
        let slowRoot = try CLITestHarness.makeIsolatedRoot(prefix: "cli-timeout-test")
        defer { try? FileManager.default.removeItem(at: slowRoot) }
        let slowPaths = AppPaths.isolated(root: slowRoot)
        try FileManager.default.createDirectory(
            at: slowPaths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true),
            withIntermediateDirectories: true
        )
        let brewMarker = slowRoot.appendingPathComponent("brew-invoked", isDirectory: false)
        let slowBrew = """
            #!/bin/sh
            echo invoked > "\(brewMarker.path)"
            sleep 3
            echo "Homebrew 7.0.21"
            """
        try slowBrew.write(to: slowPaths.homebrewExecutableURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: slowPaths.homebrewExecutableURL.path)

        // Both `status --json` and `rack_inspect_env` are zero-subprocess in v2 so neither invokes `slowBrew`.
        let fastStatus = try CLITestHarness.runCLI(
            arguments: ["status", "--json"],
            root: slowRoot,
            timeoutSeconds: 10.0
        )
        #expect(fastStatus.exitCode == CLIExitCode.success.rawValue)
        let fastStatusJSON = try CLITestHarness.parseJSONObject(fastStatus.stdout)
        #expect(fastStatusJSON["ok"] as? Bool == true)
        #expect(!FileManager.default.fileExists(atPath: brewMarker.path))

        let slowSession = try MCPStdioSession(root: slowRoot)
        _ = try slowSession.initializeHandshake()
        let (_, fastInspectResp) = try slowSession.sendRequest(
            id: 200,
            method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": [:]],
            timeoutSeconds: 0.3
        )
        _ = try extractToolEnvelope(from: fastInspectResp, expectError: false)
        #expect(!FileManager.default.fileExists(atPath: brewMarker.path))
        _ = try slowSession.closeAndWait()

        // Verify `MCPStdioSession` enforces bounded request deadlines against a stalled MCP server.
        let stalledScriptURL = slowRoot.appendingPathComponent("stalled-mcp.sh", isDirectory: false)
        let stalledScript = """
            #!/bin/sh
            IFS= read -r _
            printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"stalled","version":"0.0.1"}}}'
            sleep 3
            """
        try stalledScript.write(to: stalledScriptURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: stalledScriptURL.path)
        let stalledSession = try MCPStdioSession(root: slowRoot, executableURL: stalledScriptURL, arguments: [])
        _ = try stalledSession.initializeHandshake()
        #expect(throws: RackError.self) {
            _ = try stalledSession.sendRequest(
                id: 201,
                method: "tools/call",
                params: ["name": "rack_inspect_env", "arguments": [:]],
                timeoutSeconds: 0.3
            )
        }
    }

    @Test("rack_plan_action accepts concrete vfox uninstall version and rejects missing or latest")
    func vfoxUninstallPlanValidation() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "vfox-uninstall-plan")
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()

        // Concrete version succeeds via MCP.
        let validResp = try session.sendRequest(
            id: 301,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "uninstall",
                    "targets": ["node"],
                    "version": "22.14.0",
                ],
            ]
        )
        let validEnv = try extractToolEnvelope(from: validResp.json, expectError: false)
        let validData = try #require(validEnv["data"] as? [String: Any])
        let commands = try #require(validData["suggested_cli_commands"] as? [String])
        #expect(commands == ["vfox uninstall nodejs@22.14.0"])

        // Missing version and "latest" are rejected cleanly.
        let missingResp = try session.sendRequest(
            id: 302,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "uninstall",
                    "targets": ["node"],
                ],
            ]
        )
        _ = try extractToolEnvelope(from: missingResp.json, expectError: true)

        let latestResp = try session.sendRequest(
            id: 303,
            method: "tools/call",
            params: [
                "name": "rack_plan_action",
                "arguments": [
                    "action": "uninstall",
                    "targets": ["node"],
                    "version": "latest",
                ],
            ]
        )
        _ = try extractToolEnvelope(from: latestResp.json, expectError: true)

        // CLI also enforces concrete version on vfox uninstall.
        let cliMissing = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "uninstall", "--target", "node", "--json"],
            root: root
        )
        #expect(cliMissing.exitCode == CLIExitCode.validationError.rawValue)

        let cliLatest = try CLITestHarness.runCLI(
            arguments: ["plan", "--action", "uninstall", "--target", "node", "--version", "latest", "--json"],
            root: root
        )
        #expect(cliLatest.exitCode == CLIExitCode.validationError.rawValue)
    }

    @Test(
        "cmdrack inventory subcommand works offline, cold-start returns stale:true, and MCP read tools meet P95 latency"
    )
    func inventoryCLIColdStartAndMCPLatency() throws {
        // 1. Pure-disk cold-start (no catalog.db) returns stale:true with Cellar receipts, zero subprocesses.
        let coldRoot = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-cold-stale")
        defer { try? FileManager.default.removeItem(at: coldRoot) }
        let coldPaths = AppPaths.isolated(root: coldRoot)
        let jqKeg = coldPaths.homebrewCellarURL.appendingPathComponent("jq/1.7.1", isDirectory: true)
        try FileManager.default.createDirectory(at: jqKeg, withIntermediateDirectories: true)
        try Data("{\"installed_on_request\":true}".utf8)
            .write(to: jqKeg.appendingPathComponent("INSTALL_RECEIPT.json"))

        let coldSession = try MCPStdioSession(root: coldRoot)
        _ = try coldSession.initializeHandshake()
        let (_, coldInspectResp) = try coldSession.sendRequest(
            id: 2, method: "tools/call",
            params: ["name": "rack_inspect_env", "arguments": ["include_vulns": true]]
        )
        let coldEnv = try extractToolEnvelope(from: coldInspectResp, expectError: false)
        #expect(coldEnv["stale"] as? Bool == true)
        #expect(coldEnv["catalog_ready"] as? Bool == false)
        let coldData = try #require(coldEnv["data"] as? [String: Any])
        let coldCatalog = try #require(coldData["catalog"] as? [String: Any])
        #expect(coldCatalog["installed_count"] as? Int == 1)
        _ = try coldSession.closeAndWait()

        // 2. Populated DB: inventory CLI + P95 latency for rack_inspect_env, rack_search_and_classify, rack_inventory.
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-latency")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let db = try DatabaseManager(paths: paths, readonly: false)
        let catalog = CatalogStore(databaseManager: db)
        let state = StateStore(databaseManager: db)
        try catalog.brewCatalog.upsert(
            BrewCatalogRecord(kind: .formula, token: "jq", desc: "JSON tool", version: "1.7.1"))
        try catalog.installedGraph.replaceInventory([
            InstalledInventoryRecord(kind: .formula, token: "jq", tap: "homebrew/core", installedVersion: "1.7.1")
        ])
        try state.setUIViewMode(.recommended)
        try db.closeAll()

        let invCLI = try CLITestHarness.runCLI(arguments: ["inventory", "--scope", "brew", "--json"], root: root)
        #expect(invCLI.exitCode == 0)
        let invJSON = try CLITestHarness.parseJSONObject(invCLI.stdout)
        #expect(invJSON["ok"] as? Bool == true)

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()
        let clock = ContinuousClock()
        var reqID = 10
        var inspectSamples: [Double] = []
        var searchSamples: [Double] = []
        var inventorySamples: [Double] = []

        // Warm up once per tool so cold page faults are excluded from steady-state P95 latency.
        for (name, args) in [
            ("rack_inspect_env", ["include_vulns": true] as [String: Any]),
            ("rack_search_and_classify", ["query": "jq", "limit": 5]),
            ("rack_inventory", ["scope": "all", "limit": 10]),
        ] {
            let (_, warmResp) = try session.sendRequest(
                id: reqID, method: "tools/call", params: ["name": name, "arguments": args]
            )
            reqID += 1
            _ = try extractToolEnvelope(from: warmResp, expectError: false)
        }

        for _ in 0..<20 {
            let t0 = clock.now
            let (_, r1) = try session.sendRequest(
                id: reqID, method: "tools/call",
                params: ["name": "rack_inspect_env", "arguments": ["include_vulns": true]]
            )
            reqID += 1
            inspectSamples.append(durationMS(t0.duration(to: clock.now)))
            _ = try extractToolEnvelope(from: r1, expectError: false)

            let t1 = clock.now
            let (_, r2) = try session.sendRequest(
                id: reqID, method: "tools/call",
                params: ["name": "rack_search_and_classify", "arguments": ["query": "jq", "limit": 5]]
            )
            reqID += 1
            searchSamples.append(durationMS(t1.duration(to: clock.now)))
            _ = try extractToolEnvelope(from: r2, expectError: false)

            let t2 = clock.now
            let (_, r3) = try session.sendRequest(
                id: reqID, method: "tools/call",
                params: ["name": "rack_inventory", "arguments": ["scope": "all", "limit": 10]]
            )
            reqID += 1
            inventorySamples.append(durationMS(t2.duration(to: clock.now)))
            _ = try extractToolEnvelope(from: r3, expectError: false)
        }
        _ = try session.closeAndWait()

        // Sanity bound over audited stdio JSON-RPC round-trip (includes mcp.jsonl AdvisoryFileLock + os_log + pipe I/O
        // under parallel subprocess contention; plain P95 < 50 ms, TSan or LLVM coverage instrumented < 100 ms).
        let isInstrumented = CLITestHarness.isInstrumentedRuntime()
        let limitMS = isInstrumented ? 100.0 : 50.0
        #expect(p95(inspectSamples) < limitMS)
        #expect(p95(searchSamples) < limitMS)
        #expect(p95(inventorySamples) < limitMS)
    }

    @Test("inventory --scope services|taps works offline via CLI and MCP with openWorldHint == false")
    func inventoryServicesAndTapsCLIAndMCP() throws {
        let root = try CLITestHarness.makeIsolatedRoot(prefix: "mcp-services-taps")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)

        let agentsDir = paths.homeDirectoryURL.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("sh.brew.redis.plist"))

        let tapDir = paths.homebrewPrefixURL.appendingPathComponent(
            "Library/Taps/bob/homebrew-utils/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: tapDir, withIntermediateDirectories: true)
        try Data("[remote \"origin\"]\n  url = https://github.com/bob/homebrew-utils.git\n".utf8)
            .write(to: tapDir.appendingPathComponent("config"))
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL, withIntermediateDirectories: true)
        try Data(#"{"trustedformulae":["bob/utils/helper"]}"#.utf8).write(to: paths.brewTrustJSONURL)

        let svcCLI = try CLITestHarness.runCLI(arguments: ["inventory", "--scope", "services", "--json"], root: root)
        #expect(svcCLI.exitCode == 0)
        let svcJSON = try CLITestHarness.parseJSONObject(svcCLI.stdout)
        #expect(svcJSON["ok"] as? Bool == true)
        let svcItems = try #require((svcJSON["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(svcItems.count == 1)
        #expect(svcItems[0]["name"] as? String == "redis")
        #expect(svcItems[0]["kind"] as? String == "modern")

        let tapCLI = try CLITestHarness.runCLI(arguments: ["inventory", "--scope", "taps", "--json"], root: root)
        #expect(tapCLI.exitCode == 0)
        let tapJSON = try CLITestHarness.parseJSONObject(tapCLI.stdout)
        let tapItems = try #require((tapJSON["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(tapItems.count == 1)
        #expect(tapItems[0]["name"] as? String == "bob/utils")
        #expect(tapItems[0]["kind"] as? String == "partially_trusted_tap")
        #expect(tapItems[0]["scope"] as? String == "partial")

        let session = try MCPStdioSession(root: root)
        _ = try session.initializeHandshake()
        let (_, mcpSvcResp) = try session.sendRequest(
            id: 30, method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "services"]]
        )
        let mcpSvc = try extractToolEnvelope(from: mcpSvcResp, expectError: false)
        let mcpSvcItems = try #require((mcpSvc["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(mcpSvcItems.first?["name"] as? String == "redis")

        let (_, mcpTapResp) = try session.sendRequest(
            id: 31, method: "tools/call",
            params: ["name": "rack_inventory", "arguments": ["scope": "taps"]]
        )
        let mcpTap = try extractToolEnvelope(from: mcpTapResp, expectError: false)
        let mcpTapItems = try #require((mcpTap["data"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(mcpTapItems.first?["name"] as? String == "bob/utils")
        _ = try session.closeAndWait()
    }

    private func durationMS(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000.0
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000.0
    }

    private func p95(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
        return sorted[idx]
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

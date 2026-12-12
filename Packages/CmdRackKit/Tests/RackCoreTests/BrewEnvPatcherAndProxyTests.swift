import Foundation
import Testing
import os

@testable import RackCore

private func makeProxyTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class RecordingCommandRunner: CommandRunning, Sendable {
    typealias Responder = @Sendable (CommandSpec) throws(RackError) -> CommandOutput

    private let state: OSAllocatedUnfairLock<[CommandSpec]>
    private let responder: Responder

    init(responder: @escaping Responder) {
        self.state = OSAllocatedUnfairLock(initialState: [])
        self.responder = responder
    }

    var recordedSpecs: [CommandSpec] {
        state.withLock { $0 }
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        state.withLock { $0.append(spec) }
        return try responder(spec)
    }
}

private func loadFixtureText(named filename: String) throws -> String {
    guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures") else {
        throw RackError.ioError(path: "Fixtures/\(filename)", detail: "Test fixture missing.")
    }
    return try String(contentsOf: url, encoding: .utf8)
}

@Suite("BrewEnvPatcherAndProxy")
struct BrewEnvPatcherAndProxyTests {
    // MARK: - BrewEnvPatcher Unit Tests

    @Test("BrewEnvPatcher parses sample_brew.env and patches surgically preserving comments and unrelated keys")
    func patchPreservesCommentsAndEnforcesHomebrewInvariants() throws {
        let sample = try loadFixtureText(named: "sample_brew.env")
        let parsed = BrewEnvPatcher.parse(content: sample)

        #expect(parsed["HOMEBREW_NO_ENV_HINTS"] == "1")
        #expect(parsed["HOMEBREW_CLEANUP_MAX_AGE_DAYS"] == "14")
        #expect(parsed["http_proxy"] == "http://127.0.0.1:7890")
        #expect(parsed["https_proxy"] == "http://127.0.0.1:7890")
        #expect(parsed["no_proxy"] == "localhost,127.0.0.1,.local")

        // Update http_proxy, delete https_proxy (never write KEY=""), add all_proxy + extra key.
        let patched = BrewEnvPatcher.patch(
            content: sample,
            updates: [
                "http_proxy": "http://127.0.0.1:8080",
                "https_proxy": nil,
                "all_proxy": "http://127.0.0.1:8080",
                "no_proxy": "   ",
                "HOMEBREW_NO_ASK": "1",
            ]
        )

        #expect(patched.hasSuffix("\n"))
        #expect(patched.contains("# Homebrew user environment configuration (sample offline fixture)\n"))
        #expect(patched.contains("\n\nHOMEBREW_NO_ENV_HINTS=1\n"))
        #expect(patched.contains("HOMEBREW_CLEANUP_MAX_AGE_DAYS=14\n"))
        #expect(patched.contains("http_proxy=http://127.0.0.1:8080\n"))
        #expect(patched.contains("all_proxy=http://127.0.0.1:8080\n"))
        #expect(patched.contains("HOMEBREW_NO_ASK=1\n"))
        #expect(!patched.contains("https_proxy="))
        #expect(!patched.contains("no_proxy="))
        #expect(!patched.contains(#""""#))
    }

    @Test("BrewEnvPatcher enforces trailing newline on unterminated CRLF input and deduplicates repeated keys")
    func patchHandlesCRLFMissingNewlineDuplicatesAndEmptyOutput() {
        let crlfInput =
            "HOMEBREW_NO_ENV_HINTS=1\r\nhttp_proxy=http://old1:80\r\nhttp_proxy=http://old2:80\r\n123INVALID=skip\r\nBAD-KEY=skip\r\nNO_EQUALS_LINE"
        let parsed = BrewEnvPatcher.parse(content: crlfInput)
        #expect(parsed["http_proxy"] == "http://old2:80")
        #expect(parsed["123INVALID"] == nil)
        #expect(parsed["BAD-KEY"] == nil)

        let patched = BrewEnvPatcher.patch(
            content: crlfInput,
            updates: ["http_proxy": "http://new:8080\r\n"]
        )
        #expect(
            patched
                == "HOMEBREW_NO_ENV_HINTS=1\nhttp_proxy=http://new:8080\n123INVALID=skip\nBAD-KEY=skip\nNO_EQUALS_LINE\n"
        )

        let emptied = BrewEnvPatcher.patch(
            content: "http_proxy=http://127.0.0.1:7890\n",
            updates: ["http_proxy": nil]
        )
        #expect(emptied == "")
    }

    @Test("BrewEnvPatcher encodes proxy credentials cleanly and idempotently across edge cases")
    func proxyURLBuildingAndCredentialEncoding() throws {
        let built = try BrewEnvPatcher.buildProxyURL(
            scheme: "HTTP",
            host: "proxy.corp.example",
            port: 8080,
            username: "alice@corp",
            password: "p@ss:w/rd#1?%20"
        )
        #expect(built == "http://alice%40corp:p%40ss%3Aw%2Frd%231%3F%2520@proxy.corp.example:8080")
        #expect(BrewEnvPatcher.containsCredentials(in: built))

        let builtIPv6UserOnly = try BrewEnvPatcher.buildProxyURL(
            scheme: "https",
            host: "::1",
            port: nil,
            username: "dev user",
            password: nil
        )
        #expect(builtIPv6UserOnly == "https://dev%20user@[::1]")
        #expect(BrewEnvPatcher.containsCredentials(in: builtIPv6UserOnly))

        let builtNoCreds = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "127.0.0.1", port: 7890)
        #expect(builtNoCreds == "http://127.0.0.1:7890")
        #expect(!BrewEnvPatcher.containsCredentials(in: builtNoCreds))

        // Raw unencoded special characters inside password.
        let normalizedRaw = try BrewEnvPatcher.normalizeAndEncodeProxyURL(
            "http://alice:p@ss:w/rd#1@proxy.corp.example:8080"
        )
        #expect(normalizedRaw == "http://alice:p%40ss%3Aw%2Frd%231@proxy.corp.example:8080")

        // Idempotent against already percent-encoded credentials (no double encoding).
        let renormalized = try BrewEnvPatcher.normalizeAndEncodeProxyURL(normalizedRaw)
        #expect(renormalized == normalizedRaw)

        // Username without password + IPv6 host.
        let userOnlyNormalized = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://dev user@[::1]:7890")
        #expect(userOnlyNormalized == "http://dev%20user@[::1]:7890")

        // CredentialRedactor still cleanly masks our encoded URLs.
        #expect(CredentialRedactor.redact(normalizedRaw) == "http://***:***@proxy.corp.example:8080")

        // Non-credential URLs (including `@` in query or path) must not report embedded credentials.
        #expect(!BrewEnvPatcher.containsCredentials(in: "http://127.0.0.1:7890/pac?email=a@b.com"))
        #expect(!BrewEnvPatcher.containsCredentials(in: "not-a-url"))

        // Validation errors.
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.buildProxyURL(scheme: "", host: "127.0.0.1")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "bad host/path")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "127.0.0.1", port: 70000)
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://127.0.0.1:7890\nINJECTED=1")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("127.0.0.1:7890")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://:99999")
        }
    }

    @Test(
        "BrewEnvPatcher.apply creates 0o600 atomic file, timestamped backups with collision guard, and blocks symlinks")
    func applyCreatesBackupsPermissionsAndGuardsSymlinks() throws {
        let tempDir = try makeProxyTempDir(prefix: "brewenv-apply")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let fixedNow = Date(timeIntervalSince1970: 1_765_536_000.123)

        // Missing file + createIfMissing=false -> no-op.
        let noop = try BrewEnvPatcher.apply(
            updates: ["http_proxy": nil],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: false,
            now: fixedNow
        )
        #expect(!noop.didModifyFile)
        #expect(noop.backupURL == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.authoritativeBrewEnvURL.path))

        // Initial creation writes 0o600 atomically with no backup (file didn't exist yet).
        let first = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:7890"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        #expect(first.didModifyFile)
        #expect(first.backupURL == nil)
        let firstStat = UnsafeDarwinBridge.inspectPath(paths.authoritativeBrewEnvURL.path)
        #expect(firstStat.exists && !firstStat.isSymlink)
        #expect(firstStat.permissions == 0o600)

        // Second write at identical timestamp creates timestamped backup.
        let second = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:8080"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        let backup1 = try #require(second.backupURL)
        #expect(FileManager.default.fileExists(atPath: backup1.path))
        #expect(try String(contentsOf: backup1, encoding: .utf8) == "http_proxy=http://127.0.0.1:7890\n")
        #expect(UnsafeDarwinBridge.inspectPath(backup1.path).permissions == 0o600)

        // Third write at identical timestamp handles directory name collision cleanly.
        let third = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:9090"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        let backup2 = try #require(third.backupURL)
        #expect(backup2 != backup1)
        #expect(try String(contentsOf: backup2, encoding: .utf8) == "http_proxy=http://127.0.0.1:8080\n")

        // Symlink target at brew.env must throw .configSymlinkDetected.
        let symlinkTarget = tempDir.appendingPathComponent("external.env")
        try "HOMEBREW_NO_ENV_HINTS=1\n".write(to: symlinkTarget, atomically: true, encoding: .utf8)
        let symlinkPath = tempDir.appendingPathComponent("linked_brew.env")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: symlinkTarget)

        #expect(throws: RackError.configSymlinkDetected(path: symlinkPath.path, target: symlinkTarget.path)) {
            _ = try BrewEnvPatcher.apply(
                updates: ["http_proxy": "http://127.0.0.1:7890"],
                to: symlinkPath,
                backupRootURL: paths.backupsDirURL
            )
        }

        // Symlinked backup root must throw .configSymlinkDetected.
        let symlinkBackupRoot = tempDir.appendingPathComponent("linked-backups")
        try FileManager.default.createSymbolicLink(at: symlinkBackupRoot, withDestinationURL: tempDir)
        #expect(throws: RackError.configSymlinkDetected(path: symlinkBackupRoot.path, target: tempDir.path)) {
            _ = try BrewEnvPatcher.apply(
                updates: ["http_proxy": "http://127.0.0.1:7891"],
                to: paths.authoritativeBrewEnvURL,
                backupRootURL: symlinkBackupRoot
            )
        }
    }

    // MARK: - ProxySyncService Mode & Security Tests

    @Test("ProxySyncService blocks socks5/socks5h/socks/ftp BEFORE mutating brew.env, vfox, or StateStore")
    func manualModeBlocksUnsupportedProxyProtocolsBeforeMutation() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-socks-block")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()

        let originalBrewEnv = "HOMEBREW_NO_ENV_HINTS=1\nhttp_proxy=http://127.0.0.1:7890\n"
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try originalBrewEnv.write(to: paths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)

        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore,
            eventBus: eventBus,
            systemProxyProvider: { nil }
        )

        let blockedConfigs: [(ProxyConfig, String)] = [
            (ProxyConfig(mode: .manual, httpProxy: "socks5://127.0.0.1:1080"), "socks5"),
            (ProxyConfig(mode: .manual, httpsProxy: "socks5h://127.0.0.1:1080"), "socks5h"),
            (ProxyConfig(mode: .manual, allProxy: "socks://127.0.0.1:1080"), "socks"),
            (
                ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890", allProxy: "socks4://127.0.0.1:1080"),
                "socks4"
            ),
            (ProxyConfig(mode: .manual, httpProxy: "ftp://proxy.local:21"), "ftp"),
        ]

        for (config, expectedScheme) in blockedConfigs {
            await #expect(throws: RackError.proxyProtocolUnsupported(scheme: expectedScheme, target: "vfox")) {
                _ = try await service.apply(config)
            }
        }

        // Missing scheme is rejected before mutation as well.
        await #expect(throws: RackError.self) {
            _ = try await service.apply(ProxyConfig(mode: .manual, httpProxy: "127.0.0.1:7890"))
        }

        // Confirm zero side effects: brew.env untouched, zero vfox commands, StateStore still default `.disabled`.
        #expect(try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8) == originalBrewEnv)
        #expect(runner.recordedSpecs.isEmpty)
        #expect(try stateStore.proxyMode() == .disabled)
    }

    @Test(
        "ProxySyncService manual mode patches brew.env, syncs vfox, tightens ~/.vfox/config.yaml to 0o600, and publishes event"
    )
    func manualModeAppliesCredentialsAndTightensVfoxPermissions() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-manual")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let fixedNow = Date(timeIntervalSince1970: 1_765_540_000)

        // Seed existing ~/.vfox/config.yaml with overly permissive 0o644 permissions (matching vfox 1.1.1 behavior).
        try FileManager.default.createDirectory(at: paths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        try "proxy:\n  enable: false\n".write(to: paths.vfoxConfigFileURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o644, atPath: paths.vfoxConfigFileURL.path)

        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
        }
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore,
            eventBus: eventBus,
            systemProxyProvider: { nil },
            nowProvider: { fixedNow }
        )

        let stream = await eventBus.subscribe()
        let config = ProxyConfig(
            mode: .manual,
            httpProxy: "http://alice:p@ss#1@proxy.corp.example:8080",
            httpsProxy: "http://alice:p@ss#1@proxy.corp.example:8080",
            noProxy: " localhost , 127.0.0.1 , , .corp.example "
        )

        let result = try await service.apply(config)
        let expectedEncoded = "http://alice:p%40ss%231@proxy.corp.example:8080"

        #expect(result.mode == .manual)
        #expect(result.appliedConfig.httpProxy == expectedEncoded)
        #expect(result.appliedConfig.httpsProxy == expectedEncoded)
        #expect(result.appliedConfig.noProxy == "localhost,127.0.0.1,.corp.example")
        #expect(result.vfoxConfigPermissionsTightened)
        #expect(result.runtimeEnvironment["http_proxy"] == expectedEncoded)
        #expect(result.runtimeEnvironment["HTTPS_PROXY"] == expectedEncoded)
        #expect(result.runtimeEnvironment["no_proxy"] == "localhost,127.0.0.1,.corp.example")
        #expect(result.runtimeEnvironment["NO_PROXY"] == "localhost,127.0.0.1,.corp.example")

        // Verify brew.env on disk (`0o600`, unquoted, trailing newline).
        let brewEnvText = try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8)
        #expect(brewEnvText.contains("http_proxy=\(expectedEncoded)\n"))
        #expect(brewEnvText.contains("https_proxy=\(expectedEncoded)\n"))
        #expect(brewEnvText.contains("no_proxy=localhost,127.0.0.1,.corp.example\n"))
        #expect(UnsafeDarwinBridge.inspectPath(paths.authoritativeBrewEnvURL.path).permissions == 0o600)

        // Verify vfox commands and tightened 0o600 permissions on ~/.vfox/config.yaml.
        #expect(runner.recordedSpecs.count == 2)
        #expect(runner.recordedSpecs[0].arguments == ["config", "proxy.url", expectedEncoded])
        #expect(runner.recordedSpecs[1].arguments == ["config", "proxy.enable", "true"])
        #expect(UnsafeDarwinBridge.inspectPath(paths.vfoxConfigFileURL.path).permissions == 0o600)

        // Verify StateStore + event publication + direct runtimeEnvironment(for: .manual).
        #expect(try stateStore.proxyMode() == .manual)
        #expect(try service.currentEffectiveProxyConfig() == result.appliedConfig)
        #expect(service.runtimeEnvironment(for: result.appliedConfig) == result.runtimeEnvironment)

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .proxyConfigChanged(mode: .manual, timestamp: fixedNow))

        // Manual mode without credentials should not tighten vfox config permissions.
        let noCredResult = try await service.apply(
            ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890")
        )
        #expect(!noCredResult.vfoxConfigPermissionsTightened)

        // Manual mode with only no_proxy unsets vfox proxy.
        let noProxyOnly = try await service.apply(
            ProxyConfig(mode: .manual, noProxy: "localhost")
        )
        #expect(noProxyOnly.appliedConfig.noProxy == "localhost")
        #expect(
            runner.recordedSpecs.suffix(2).map(\.arguments) == [
                ["config", "--unset", "proxy.url"],
                ["config", "--unset", "proxy.enable"],
            ])

        // Manual mode with symlinked ~/.vfox/config.yaml and credentials throws .configSymlinkDetected.
        try FileManager.default.removeItem(at: paths.vfoxConfigFileURL)
        let extConfig = tempDir.appendingPathComponent("ext-vfox.yaml")
        try "proxy: {}\n".write(to: extConfig, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: paths.vfoxConfigFileURL, withDestinationURL: extConfig)

        await #expect(
            throws: RackError.configSymlinkDetected(
                path: paths.vfoxConfigFileURL.path,
                target: extConfig.path
            )
        ) {
            _ = try await service.apply(
                ProxyConfig(mode: .manual, httpsProxy: "http://bob:secret@127.0.0.1:7890")
            )
        }
    }

    @Test("ProxySyncService system mode computes runtime ENV without writing brew.env or calling vfox")
    func systemModeNeverPersistsCredentialsToDisk() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-system")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let fixedNow = Date(timeIntervalSince1970: 1_765_541_000)

        let systemSettings = UnsafeDarwinBridge.SystemProxySettings(
            http: .init(host: "127.0.0.1", port: 7890),
            https: .init(host: "::1", port: 7890),
            socks: .init(host: "127.0.0.1", port: 7891),
            exceptionsList: ["*.local", "169.254/16"],
            excludeSimpleHostnames: true
        )

        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore,
            eventBus: eventBus,
            systemProxyProvider: { systemSettings },
            nowProvider: { fixedNow }
        )

        let stream = await eventBus.subscribe()
        let result = try await service.apply(ProxyConfig(mode: .system))

        #expect(result.mode == .system)
        #expect(result.brewEnvBackupURL == nil)
        #expect(!result.vfoxConfigPermissionsTightened)
        #expect(!FileManager.default.fileExists(atPath: paths.authoritativeBrewEnvURL.path))
        #expect(runner.recordedSpecs.isEmpty)

        #expect(result.runtimeEnvironment["http_proxy"] == "http://127.0.0.1:7890")
        #expect(result.runtimeEnvironment["HTTP_PROXY"] == "http://127.0.0.1:7890")
        #expect(result.runtimeEnvironment["https_proxy"] == "http://[::1]:7890")
        #expect(result.runtimeEnvironment["HTTPS_PROXY"] == "http://[::1]:7890")
        #expect(result.runtimeEnvironment["all_proxy"] == "socks5://127.0.0.1:7891")
        #expect(result.runtimeEnvironment["ALL_PROXY"] == "socks5://127.0.0.1:7891")
        #expect(result.runtimeEnvironment["no_proxy"] == "*.local,169.254/16,localhost")
        #expect(result.runtimeEnvironment["NO_PROXY"] == "*.local,169.254/16,localhost")

        #expect(try stateStore.proxyMode() == .system)
        #expect(try service.currentEffectiveProxyConfig() == result.appliedConfig)
        #expect(service.runtimeEnvironment(for: ProxyConfig(mode: .system)) == result.runtimeEnvironment)

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .proxyConfigChanged(mode: .system, timestamp: fixedNow))

        // Verify nil system settings degrade cleanly to empty ENV.
        let emptySystemService = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            systemProxyProvider: { nil }
        )
        #expect(emptySystemService.runtimeEnvironment(for: ProxyConfig(mode: .system)).isEmpty)
        let nilResult = try await emptySystemService.apply(ProxyConfig(mode: .system))
        #expect(nilResult.runtimeEnvironment.isEmpty)
    }

    @Test(
        "ProxySyncService disabled mode strips brew.env proxy lines, unsets vfox proxy, and preserves non-proxy settings"
    )
    func disabledModeClearsBothEnginesCleanly() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-disabled")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let eventBus = RackEventBus()
        let fixedNow = Date(timeIntervalSince1970: 1_765_542_000)

        let sample = try loadFixtureText(named: "sample_brew.env")
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try sample.write(to: paths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)

        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 2)
        }
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore,
            eventBus: eventBus,
            systemProxyProvider: { nil },
            nowProvider: { fixedNow }
        )

        let stream = await eventBus.subscribe()
        let result = try await service.apply(ProxyConfig(mode: .disabled))

        #expect(result.mode == .disabled)
        #expect(result.runtimeEnvironment.isEmpty)
        #expect(result.brewEnvBackupURL != nil)
        #expect(service.runtimeEnvironment(for: ProxyConfig(mode: .disabled)).isEmpty)

        let updatedBrewEnv = try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8)
        #expect(updatedBrewEnv.contains("HOMEBREW_NO_ENV_HINTS=1\n"))
        #expect(!updatedBrewEnv.contains("http_proxy="))
        #expect(!updatedBrewEnv.contains("https_proxy="))
        #expect(!updatedBrewEnv.contains("no_proxy="))

        #expect(
            runner.recordedSpecs.map(\.arguments) == [
                ["config", "--unset", "proxy.url"],
                ["config", "--unset", "proxy.enable"],
            ])
        #expect(try stateStore.proxyMode() == .disabled)
        #expect(try service.currentEffectiveProxyConfig() == ProxyConfig(mode: .disabled))

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .proxyConfigChanged(mode: .disabled, timestamp: fixedNow))

        // Also test syncVfox: false path.
        _ = try await service.apply(ProxyConfig(mode: .disabled), syncVfox: false)
        #expect(runner.recordedSpecs.count == 2)
    }

    @Test("ProxySyncService reads native SSOT (brew.env + vfox config --list) and detects system brew.env overrides")
    func readNativeSnapshotAndSystemOverrideDetection() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-ssot")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(
            root: tempDir,
            environment: ["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY": "1"]
        )

        // Write system /etc/homebrew/brew.env and prefix etc/homebrew/brew.env with proxy keys.
        let etcURL = paths.systemBrewEnvURLs[0]
        let prefixEtcURL = paths.systemBrewEnvURLs[1]
        try FileManager.default.createDirectory(
            at: etcURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: prefixEtcURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "http_proxy=http://corp-sys:8080\nHOMEBREW_SYSTEM_ENV_TAKES_PRIORITY=1\n".write(
            to: etcURL,
            atomically: true,
            encoding: .utf8
        )
        try "https_proxy=http://prefix-sys:8443\nftp_proxy=http://prefix-sys:2121\n".write(
            to: prefixEtcURL,
            atomically: true,
            encoding: .utf8
        )

        let vfoxListOutput = """
            plugin.http.timeout = 0s
            proxy.url = http://127.0.0.1:7890
            proxy.enable = true
            malformed_line_without_equals
             = ignored_empty_key
            path.mode = baseline
            """
        let runner = RecordingCommandRunner { spec in
            #expect(spec.arguments == ["config", "--list"])
            return CommandOutput(exitCode: 0, stdout: Data(vfoxListOutput.utf8), stderr: Data(), durationMS: 4)
        }

        // Without StateStore, vfox proxy active infers .manual mode and falls back to vfox URL when brew.env is absent.
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: nil,
            systemProxyProvider: { nil }
        )

        let snapshot = try await service.readNativeSnapshot()
        #expect(snapshot.mode == .manual)
        #expect(snapshot.vfoxConfigAvailable)
        #expect(snapshot.vfoxProxyEnabled)
        #expect(snapshot.vfoxProxyURL == "http://127.0.0.1:7890")
        #expect(snapshot.effectiveConfig.httpProxy == "http://127.0.0.1:7890")
        #expect(snapshot.effectiveConfig.httpsProxy == "http://127.0.0.1:7890")
        #expect(snapshot.systemEnvTakesPriority)
        #expect(snapshot.systemOverrideWarnings.count == 2)
        #expect(snapshot.systemOverrideWarnings[0].overridingKeys == ["http_proxy"])
        #expect(snapshot.systemOverrideWarnings[1].overridingKeys == ["ftp_proxy", "https_proxy"])

        // When vfox fails to run and brew.env is empty, degrades gracefully to .disabled + vfoxConfigAvailable == false.
        let envOnlyPaths = AppPaths.isolated(
            root: tempDir.appendingPathComponent("env-only"),
            environment: ["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY": "1"]
        )
        let failingRunner = RecordingCommandRunner { _ throws(RackError) in
            throw .commandFailed(command: "vfox config --list", exitCode: 127, stderrSummary: "not found")
        }
        let degradedService = ProxySyncService(
            paths: envOnlyPaths,
            commandRunner: failingRunner,
            stateStore: nil,
            systemProxyProvider: { nil }
        )
        let degradedSnapshot = try await degradedService.readNativeSnapshot()
        #expect(degradedSnapshot.mode == .disabled)
        #expect(!degradedSnapshot.vfoxConfigAvailable)
        #expect(!degradedSnapshot.vfoxProxyEnabled)
        #expect(degradedSnapshot.vfoxProxyURL == nil)
        #expect(degradedSnapshot.systemEnvTakesPriority)
        #expect(degradedSnapshot.systemOverrideWarnings.count == 1)
        #expect(degradedSnapshot.systemOverrideWarnings[0].overridingKeys.isEmpty)

        // With StateStore explicitly set to `.system`, readNativeSnapshot reflects system proxy config.
        let dbManager = try DatabaseManager(paths: envOnlyPaths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        try stateStore.setProxyMode(.system)

        let systemService = ProxySyncService(
            paths: envOnlyPaths,
            commandRunner: failingRunner,
            stateStore: stateStore,
            systemProxyProvider: {
                UnsafeDarwinBridge.SystemProxySettings(
                    http: .init(host: "127.0.0.1", port: 9000),
                    https: nil,
                    socks: nil,
                    exceptionsList: [],
                    excludeSimpleHostnames: false
                )
            }
        )
        let sysSnapshot = try await systemService.readNativeSnapshot()
        #expect(sysSnapshot.mode == .system)
        #expect(sysSnapshot.effectiveConfig.httpProxy == "http://127.0.0.1:9000")
    }
}

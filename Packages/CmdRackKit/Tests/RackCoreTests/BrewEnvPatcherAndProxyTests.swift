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
    typealias Responder = @Sendable (CommandSpec) async throws(RackError) -> CommandOutput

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
        return try await responder(spec)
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

    @Test("BrewEnvPatcher handles CRLF, indented keys, duplicates, strict UTF-8, and empty output")
    func patchHandlesCRLFIndentedKeysDuplicatesStrictUTF8AndEmptyOutput() throws {
        let crlfInput =
            "HOMEBREW_NO_ENV_HINTS=1\r\n  \thttp_proxy=http://old1:80\r\nhttp_proxy=http://old2:80\r\n\thttps_proxy=http://indented:80\r\n123INVALID=skip\r\nBAD-KEY=skip\r\nNO_EQUALS_LINE"
        let parsed = BrewEnvPatcher.parse(content: crlfInput)
        #expect(parsed["http_proxy"] == "http://old2:80")
        #expect(parsed["https_proxy"] == "http://indented:80")
        #expect(parsed["123INVALID"] == nil)
        #expect(parsed["BAD-KEY"] == nil)

        let patched = BrewEnvPatcher.patch(
            content: crlfInput,
            updates: [
                "http_proxy": "http://new:8080\r\n",
                "https_proxy": nil,
            ]
        )
        #expect(
            patched
                == "HOMEBREW_NO_ENV_HINTS=1\nhttp_proxy=http://new:8080\n123INVALID=skip\nBAD-KEY=skip\nNO_EQUALS_LINE\n"
        )

        let emptied = BrewEnvPatcher.patch(
            content: "  http_proxy=http://127.0.0.1:7890\n",
            updates: ["http_proxy": nil]
        )
        #expect(emptied == "")

        // Strict UTF-8 check rejects corrupt binary brew.env before patching or backing up.
        let tempDir = try makeProxyTempDir(prefix: "brewenv-utf8")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let corruptURL = tempDir.appendingPathComponent("brew.env")
        try Data([0xFF, 0xFE, 0x80, 0x81]).write(to: corruptURL)

        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.readEntries(from: corruptURL)
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.apply(updates: ["http_proxy": "http://127.0.0.1:7890"], to: corruptURL)
        }
    }

    @Test("BrewEnvPatcher encodes credentials cleanly without reinterpreting path @ or leaking malformed URLs")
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

        let builtBracketedIPv6 = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "[::1]", port: 7890)
        #expect(builtBracketedIPv6 == "http://[::1]:7890")

        let builtNoCreds = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "127.0.0.1", port: 7890)
        #expect(builtNoCreds == "http://127.0.0.1:7890")
        #expect(!BrewEnvPatcher.containsCredentials(in: builtNoCreds))

        // Standard URL with `@` in path MUST NOT reinterpret path as userinfo or change host.
        let pathAtURL = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://proxy.example/path@other.example")
        #expect(pathAtURL == "http://proxy.example/path@other.example")
        #expect(!BrewEnvPatcher.containsCredentials(in: pathAtURL))

        // Raw unencoded special characters inside password (including `#`, `/`, `:`, `@`).
        let normalizedRaw = try BrewEnvPatcher.normalizeAndEncodeProxyURL(
            "http://alice:p@ss:w/rd#1@proxy.corp.example:8080"
        )
        #expect(normalizedRaw == "http://alice:p%40ss%3Aw%2Frd%231@proxy.corp.example:8080")

        let hashPasswordRaw = try BrewEnvPatcher.normalizeAndEncodeProxyURL(
            "http://alice:123#45@proxy.corp.example:8080"
        )
        #expect(hashPasswordRaw == "http://alice:123%2345@proxy.corp.example:8080")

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

        // Strict host delimiter rejection (#13).
        for badHost in [
            "bad host",
            "evil.com@good.com",
            "host/path",
            "host?query",
            "host#frag",
            "host\\path",
            "host\r\n",
            "[::1",
        ] {
            #expect(throws: RackError.self) {
                _ = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: badHost)
            }
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.buildProxyURL(scheme: "", host: "127.0.0.1")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.buildProxyURL(scheme: "http", host: "127.0.0.1", port: 70000)
        }

        // Scalar-level CRLF (`\r\n` grapheme cluster) and control character checks (#14).
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("")
        }
        #expect(throws: RackError.self) {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://127.0.0.1:7890\r\nINJECTED=1")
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

        // Ambiguous malformed URL with password containing `/` must NOT leak raw string into error detail (#15, #16).
        do {
            _ = try BrewEnvPatcher.normalizeAndEncodeProxyURL("http://proxy.example/s3cr3t path@other.example")
            Issue.record("Expected malformed proxy URL to throw")
        } catch let error {
            #expect(error.code == "network_error")
            let description = error.errorDescription ?? ""
            #expect(!description.contains("s3cr3t"))
            #expect(!description.contains("other.example"))
        }
    }

    @Test("BrewEnvPatcher.apply handles idempotent 0o600 no-ops, permission-only tightening, backups, and symlinks")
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

        // Identical content + already 0o600 -> skips redundant backup and rewrite (#12).
        let idempotent = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:7890"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        #expect(!idempotent.didModifyFile)
        #expect(idempotent.backupURL == nil)

        // Identical content but overly permissive 0o644 -> rewrites to 0o600 and reports didModifyFile == true (#12).
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o644, atPath: paths.authoritativeBrewEnvURL.path)
        let permTighten = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:7890"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        #expect(permTighten.didModifyFile)
        #expect(permTighten.backupURL != nil)
        #expect(UnsafeDarwinBridge.inspectPath(paths.authoritativeBrewEnvURL.path).permissions == 0o600)

        // Content change at identical timestamp creates second backup with collision suffix.
        let second = try BrewEnvPatcher.apply(
            updates: ["http_proxy": "http://127.0.0.1:8080"],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            now: fixedNow
        )
        let backup2 = try #require(second.backupURL)
        #expect(backup2 != permTighten.backupURL)
        #expect(FileManager.default.fileExists(atPath: backup2.path))
        #expect(try String(contentsOf: backup2, encoding: .utf8) == "http_proxy=http://127.0.0.1:7890\n")
        #expect(UnsafeDarwinBridge.inspectPath(backup2.path).permissions == 0o600)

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

    @Test("ProxySyncService blocks socks5/ftp and control chars in no_proxy BEFORE mutating brew.env or vfox")
    func manualModeBlocksUnsupportedProtocolsAndNoProxyLineBreaksBeforeMutation() async throws {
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

        // Missing scheme, CRLF in URL, and embedded line breaks in no_proxy (#24) are rejected before any mutation.
        await #expect(throws: RackError.self) {
            _ = try await service.apply(ProxyConfig(mode: .manual, httpProxy: "127.0.0.1:7890"))
        }
        await #expect(throws: RackError.self) {
            _ = try await service.apply(ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890\r\nBAD=1"))
        }
        await #expect(throws: RackError.self) {
            _ = try await service.apply(
                ProxyConfig(
                    mode: .manual, httpProxy: "http://127.0.0.1:7890", noProxy: "localhost\r\nHOMEBREW_NO_ASK=1")
            )
        }
        await #expect(throws: RackError.self) {
            _ = try await service.apply(
                ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890", noProxy: "localhost\n127.0.0.1")
            )
        }

        // Confirm zero side effects: brew.env untouched, zero vfox commands, StateStore still default `.disabled`.
        #expect(try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8) == originalBrewEnv)
        #expect(runner.recordedSpecs.isEmpty)
        #expect(try stateStore.proxyMode() == .disabled)
    }

    @Test("ProxySyncService manual mode tightens ~/.vfox/config.yaml BEFORE proxy.enable and publishes event")
    func manualModeAppliesCredentialsTightensBeforeEnableAndPublishesEvent() async throws {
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

        let permissionsObservedBeforeEnable = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let runner = RecordingCommandRunner { spec in
            if spec.arguments == ["config", "proxy.enable", "true"] {
                let perms = UnsafeDarwinBridge.inspectPath(paths.vfoxConfigFileURL.path).permissions
                permissionsObservedBeforeEnable.withLock { $0 = perms }
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 5)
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
            noProxy: " localhost , 127.0.0.1 ,\t, .corp.example "
        )

        let result = try await service.apply(config)
        let expectedEncoded = "http://alice:p%40ss%231@proxy.corp.example:8080"

        // #23: Permissions MUST already be 0o600 BEFORE `vfox config proxy.enable true` executes.
        #expect(permissionsObservedBeforeEnable.withLock { $0 } == 0o600)

        #expect(result.mode == .manual)
        #expect(result.appliedConfig.httpProxy == expectedEncoded)
        #expect(result.appliedConfig.httpsProxy == expectedEncoded)
        #expect(result.appliedConfig.noProxy == "localhost,127.0.0.1,.corp.example")
        #expect(result.vfoxConfigPermissionsTightened)
        #expect(result.runtimeEnvironmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)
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

        // #26: Compare full recorded argument sequence directly without indexing after #expect.
        #expect(
            runner.recordedSpecs.map(\.arguments) == [
                ["config", "--list"],
                ["config", "proxy.url", expectedEncoded],
                ["config", "proxy.enable", "true"],
            ]
        )
        #expect(UnsafeDarwinBridge.inspectPath(paths.vfoxConfigFileURL.path).permissions == 0o600)

        // Verify StateStore + event publication + direct runtimeEnvironment(for: .manual) (#27: finishAll before iterate).
        #expect(try stateStore.proxyMode() == .manual)
        #expect(try service.currentEffectiveProxyConfig() == result.appliedConfig)
        #expect(service.runtimeEnvironment(for: result.appliedConfig) == result.runtimeEnvironment)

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
            ]
        )

        await eventBus.finishAll()
        var events: [RackDomainEvent] = []
        for await event in stream {
            events.append(event)
        }
        #expect(events.first == .proxyConfigChanged(mode: .manual, timestamp: fixedNow))
        #expect(events.count == 3)

        // Manual mode with symlinked ~/.vfox/config.yaml and credentials throws .configSymlinkDetected & rolls back brew.env.
        let brewEnvBeforeSymlinkFailure = try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8)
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
        #expect(try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8) == brewEnvBeforeSymlinkFailure)
    }

    @Test("ProxySyncService strips inherited proxy vars in subprocesses and preserves unrelated env vars (#19)")
    func runtimeEnvironmentMutationAndCommandSpecRemovals() throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-env-strip")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            systemProxyProvider: { nil }
        )

        let inherited: [String: String] = [
            "HTTP_PROXY": "http://stale:8080",
            "http_proxy": "http://stale:8080",
            "HTTPS_PROXY": "http://stale:8443",
            "https_proxy": "http://stale:8443",
            "ALL_PROXY": "socks5://stale:1080",
            "all_proxy": "socks5://stale:1080",
            "NO_PROXY": "stale.local",
            "no_proxy": "stale.local",
            "KEEP_ME": "preserved_value",
        ]

        // Applying `.disabled` strips ALL 8 managed proxy keys while preserving unrelated vars.
        let disabledEnv = service.applyingRuntimeEnvironment(for: ProxyConfig(mode: .disabled), to: inherited)
        for key in ProxySyncService.managedProxyEnvironmentKeys {
            #expect(disabledEnv[key] == nil, "Expected \(key) to be removed")
        }
        #expect(disabledEnv["KEEP_ME"] == "preserved_value")

        // Applying `.manual` with only `http_proxy` removes stale `HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY` and sets new `http_proxy`.
        let reconfiguredConfig = ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890")
        let mutation = service.runtimeEnvironmentMutation(for: reconfiguredConfig)
        #expect(mutation.removals == ProxySyncService.managedProxyEnvironmentKeys)
        #expect(mutation.additions == ["http_proxy": "http://127.0.0.1:7890", "HTTP_PROXY": "http://127.0.0.1:7890"])

        let pipeRunner = StructuredPipeRunner(
            processRole: .gui,
            paths: paths,
            inheritedEnvironment: inherited
        )
        let spec = CommandSpec(
            executablePath: "/usr/bin/env",
            environmentAdditions: mutation.additions,
            environmentRemovals: mutation.removals
        )
        let builtEnv = pipeRunner.buildEnvironmentDictionary(for: spec)
        #expect(builtEnv["http_proxy"] == "http://127.0.0.1:7890")
        #expect(builtEnv["HTTP_PROXY"] == "http://127.0.0.1:7890")
        #expect(builtEnv["https_proxy"] == nil)
        #expect(builtEnv["HTTPS_PROXY"] == nil)
        #expect(builtEnv["all_proxy"] == nil)
        #expect(builtEnv["ALL_PROXY"] == nil)
        #expect(builtEnv["no_proxy"] == nil)
        #expect(builtEnv["NO_PROXY"] == nil)
        #expect(builtEnv["KEEP_ME"] == "preserved_value")

        let interactiveSpec = InteractiveCommandSpec(
            engine: .brew,
            taskTitle: "Install jq",
            executablePath: "/opt/homebrew/bin/brew",
            arguments: ["install", "jq"],
            environmentAdditions: mutation.additions,
            environmentRemovals: mutation.removals
        )
        #expect(interactiveSpec.environmentRemovals == ProxySyncService.managedProxyEnvironmentKeys)
    }

    @Test("ProxySyncService rolls back brew.env and vfox on partial failure and reports double failures (#21)")
    func rollbackOnPartialApplyFailureAndDoubleFailureReporting() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-rollback")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let initialBrewEnv = "HOMEBREW_NO_ENV_HINTS=1\nhttp_proxy=http://old:7890\n"
        try initialBrewEnv.write(to: paths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o644, atPath: paths.authoritativeBrewEnvURL.path)

        let failOnEnableRunner = RecordingCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("proxy.url = http://old:7890\nproxy.enable = true\n".utf8),
                    stderr: Data(),
                    durationMS: 1
                )
            }
            if spec.arguments == ["config", "proxy.enable", "true"] {
                // Fail only on the new apply, succeed on rollback restore!
                let calls = spec.arguments
                _ = calls
                throw .commandFailed(command: "vfox config proxy.enable true", exitCode: 1, stderrSummary: "disk full")
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }

        // First test: proxy.enable fails on first attempt, then rollback succeeds (restoring old URL & brew.env).
        let enableAttempts = OSAllocatedUnfairLock(initialState: 0)
        let rollbackSuccessRunner = RecordingCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("proxy.url = http://old:7890\nproxy.enable = true\n".utf8),
                    stderr: Data(),
                    durationMS: 1
                )
            }
            if spec.arguments == ["config", "proxy.enable", "true"] {
                let attempt = enableAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    throw .commandFailed(
                        command: "vfox config proxy.enable true", exitCode: 1, stderrSummary: "transient fail")
                }
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }

        let rollbackService = ProxySyncService(
            paths: paths,
            commandRunner: rollbackSuccessRunner,
            systemProxyProvider: { nil }
        )
        await #expect(throws: RackError.self) {
            _ = try await rollbackService.apply(ProxyConfig(mode: .manual, httpProxy: "http://new:8080"))
        }
        // brew.env bytes AND original 0o644 permissions are cleanly restored!
        #expect(try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8) == initialBrewEnv)
        #expect(UnsafeDarwinBridge.inspectPath(paths.authoritativeBrewEnvURL.path).permissions == 0o644)
        #expect(
            rollbackSuccessRunner.recordedSpecs.map(\.arguments) == [
                ["config", "--list"],
                ["config", "proxy.url", "http://new:8080"],
                ["config", "proxy.enable", "true"],
                ["config", "proxy.url", "http://old:7890"],
                ["config", "proxy.enable", "true"],
            ]
        )

        // Second test: double failure (apply fails AND vfox rollback fails) surfaces backup + rollback details.
        let doubleFailService = ProxySyncService(
            paths: paths,
            commandRunner: failOnEnableRunner,
            systemProxyProvider: { nil }
        )
        do {
            _ = try await doubleFailService.apply(ProxyConfig(mode: .manual, httpProxy: "http://new:8080"))
            Issue.record("Expected partial-apply rollback failure to throw")
        } catch let error {
            #expect(error.code == "io_error")
            let desc = error.errorDescription ?? ""
            #expect(desc.contains("rollback failed"))
            #expect(desc.contains("Backup:"))
        }

        // Third test: StateStore failure on a fresh brew.env deletes the newly created brew.env and rolls back vfox.
        let freshPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("fresh-state-fail"))
        let closedDB = try DatabaseManager(paths: freshPaths, readonly: false)
        try closedDB.closeAll()
        let closedStateStore = StateStore(databaseManager: closedDB)

        let freshRunner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let freshService = ProxySyncService(
            paths: freshPaths,
            commandRunner: freshRunner,
            stateStore: closedStateStore,
            systemProxyProvider: { nil }
        )
        await #expect(throws: RackError.self) {
            _ = try await freshService.apply(ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890"))
        }
        #expect(!FileManager.default.fileExists(atPath: freshPaths.authoritativeBrewEnvURL.path))
        #expect(
            freshRunner.recordedSpecs.suffix(2).map(\.arguments) == [
                ["config", "--unset", "proxy.url"],
                ["config", "--unset", "proxy.enable"],
            ]
        )

        // Fourth test: `.disabled` partial failure on `--unset proxy.enable` rolls back brew.env and vfox.
        let disablePaths = AppPaths.isolated(root: tempDir.appendingPathComponent("disable-rollback"))
        try FileManager.default.createDirectory(
            at: disablePaths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try initialBrewEnv.write(to: disablePaths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)
        let disableFailRunner = RecordingCommandRunner { spec throws(RackError) in
            if spec.arguments == ["config", "--list"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("proxy.url = http://old:7890\nproxy.enable = true\n".utf8),
                    stderr: Data(),
                    durationMS: 1
                )
            }
            if spec.arguments == ["config", "--unset", "proxy.enable"] {
                throw .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "failed unset")
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let disableRollbackService = ProxySyncService(
            paths: disablePaths,
            commandRunner: disableFailRunner,
            systemProxyProvider: { nil }
        )
        await #expect(throws: RackError.self) {
            _ = try await disableRollbackService.apply(ProxyConfig(mode: .disabled))
        }
        #expect(try String(contentsOf: disablePaths.authoritativeBrewEnvURL, encoding: .utf8) == initialBrewEnv)
    }

    @Test("ProxySyncService serializes overlapping apply calls in strict FIFO order (#22)")
    func overlappingApplyCallsExecuteSerially() async throws {
        let tempDir = try makeProxyTempDir(prefix: "proxy-serial")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)

        let activeInFlight = OSAllocatedUnfairLock(initialState: 0)
        let maxObservedConcurrency = OSAllocatedUnfairLock(initialState: 0)
        let runner = RecordingCommandRunner { _ in
            let current = activeInFlight.withLock { count -> Int in
                count += 1
                return count
            }
            maxObservedConcurrency.withLock { $0 = max($0, current) }
            try? await Task.sleep(for: .milliseconds(15))
            activeInFlight.withLock { $0 -= 1 }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 15)
        }

        let service = ProxySyncService(
            paths: paths,
            commandRunner: runner,
            stateStore: stateStore,
            systemProxyProvider: { nil }
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for port in 7890..<7894 {
                group.addTask {
                    _ = try await service.apply(ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:\(port)"))
                }
            }
            try await group.waitForAll()
        }

        #expect(maxObservedConcurrency.withLock { $0 } == 1)
        #expect(try stateStore.proxyMode() == .manual)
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
        #expect(try await service.effectiveProxyConfig() == result.appliedConfig)
        #expect(service.runtimeEnvironment(for: ProxyConfig(mode: .system)) == result.runtimeEnvironment)

        await eventBus.finishAll()
        var events: [RackDomainEvent] = []
        for await event in stream {
            events.append(event)
        }
        #expect(events == [.proxyConfigChanged(mode: .system, timestamp: fixedNow)])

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
                ["config", "--list"],
                ["config", "--unset", "proxy.url"],
                ["config", "--unset", "proxy.enable"],
            ]
        )
        #expect(try stateStore.proxyMode() == .disabled)
        #expect(try service.currentEffectiveProxyConfig() == ProxyConfig(mode: .disabled))

        await eventBus.finishAll()
        var events: [RackDomainEvent] = []
        for await event in stream {
            events.append(event)
        }
        #expect(events == [.proxyConfigChanged(mode: .disabled, timestamp: fixedNow)])

        // Also test syncVfox: false path.
        _ = try await service.apply(ProxyConfig(mode: .disabled), syncVfox: false)
        #expect(runner.recordedSpecs.count == 3)
    }

    @Test("ProxySyncService reads native SSOT, unifies sync/async effective config (#20), and detects system overrides")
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

        // #20: Synchronous `currentEffectiveProxyConfig()` matches `readNativeSnapshot()` via cached vfox observation!
        #expect(try service.currentEffectiveProxyConfig() == snapshot.effectiveConfig)
        #expect(try await service.effectiveProxyConfig() == snapshot.effectiveConfig)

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
        #expect(try degradedService.currentEffectiveProxyConfig() == ProxyConfig(mode: .disabled))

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
        #expect(try systemService.currentEffectiveProxyConfig() == sysSnapshot.effectiveConfig)
    }
}

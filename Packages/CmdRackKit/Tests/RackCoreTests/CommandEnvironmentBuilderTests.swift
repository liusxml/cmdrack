import Foundation
import Testing

@testable import RackCore

@Suite("CommandEnvironmentBuilder & TypedCommandDescriptor")
struct CommandEnvironmentBuilderTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("TypedCommandDescriptor factories enforce --yes scoping, HOMEBREW_NO_AUTOREMOVE, and lock targets")
    func typedCommandDescriptorContracts() throws {
        let paths = AppPaths.isolated(root: URL(fileURLWithPath: "/tmp/cmdrack-tcd", isDirectory: true))

        let install = try TypedCommandDescriptor.brewInstall(paths: paths, targets: ["jq"], isCask: false)
        #expect(install.lane == .laneBPTY)
        #expect(install.autoYesFlag == true)
        #expect(install.arguments == ["install", "--formula", "--yes", "jq"])
        #expect(install.dryRunCapability.flag == "--dry-run")
        #expect(install.mandatoryEnvFlags.contains(.homebrewNoAutoUpdate))
        #expect(install.externalLocks == [.brewFormula("jq")])
        #expect(install.toCommandSpec().outputByteLimit == CommandSpec.defaultOutputByteLimit)

        let installDry = try TypedCommandDescriptor.brewInstall(
            paths: paths, targets: ["zed"], isCask: true, dryRun: true)
        #expect(installDry.lane == .laneARead)
        #expect(installDry.intentKind == .dryRun)
        #expect(installDry.autoYesFlag == false)
        #expect(installDry.arguments == ["install", "--cask", "--dry-run", "zed"])
        #expect(installDry.mandatoryEnvFlags.contains(.homebrewNoSudo))
        #expect(installDry.externalLocks == [.brewCask("zed")])

        let upgrade = try TypedCommandDescriptor.brewUpgrade(paths: paths, targets: ["jq"], isCask: false)
        #expect(upgrade.autoYesFlag == true)
        #expect(upgrade.arguments.contains("--yes"))

        let upgradeDry = try TypedCommandDescriptor.brewUpgrade(
            paths: paths, targets: ["zed"], isCask: true, dryRun: true)
        #expect(upgradeDry.lane == .laneARead)
        #expect(upgradeDry.arguments.contains("--dry-run"))

        let reinstall = try TypedCommandDescriptor.brewReinstall(paths: paths, targets: ["jq"], isCask: false)
        #expect(reinstall.autoYesFlag == true)
        #expect(reinstall.dryRunCapability == .unsupported)
        #expect(reinstall.dryRunCapability.flag == nil)

        let uninstall = try TypedCommandDescriptor.brewUninstall(
            paths: paths,
            targets: ["zed"],
            isCask: true,
            zap: true
        )
        #expect(uninstall.autoYesFlag == false)
        #expect(!uninstall.arguments.contains("--yes"))
        #expect(uninstall.arguments.contains("--zap"))
        #expect(uninstall.mandatoryEnvFlags.contains(.homebrewNoAutoremove))

        let uninstallDry = try TypedCommandDescriptor.brewUninstall(
            paths: paths,
            targets: ["jq"],
            isCask: false,
            dryRun: true
        )
        #expect(uninstallDry.lane == .laneARead)
        #expect(uninstallDry.mandatoryEnvFlags.contains(.homebrewNoAutoremove))
        #expect(uninstallDry.mandatoryEnvFlags.contains(.homebrewNoSudo))

        let cleanup = try TypedCommandDescriptor.brewCleanup(paths: paths, targets: ["jq"], dryRun: true)
        #expect(cleanup.lane == .laneARead)
        #expect(cleanup.mandatoryEnvFlags.contains(.homebrewNoAutoremove))
        let cleanupMut = try TypedCommandDescriptor.brewCleanup(paths: paths)
        #expect(cleanupMut.lane == .laneAWrite)

        // Lock target URL resolution.
        #expect(ExternalLockTarget.brewUpdate.lockFileURL(paths: paths).lastPathComponent == "update")
        #expect(
            ExternalLockTarget.brewFormula("jq").lockFileURL(paths: paths).lastPathComponent == "jq.formula.lock"
        )
        #expect(
            ExternalLockTarget.brewCask("zed").lockFileURL(paths: paths).lastPathComponent == "zed.cask.lock"
        )
        #expect(ExternalLockTarget.vfoxRoot.lockFileURL(paths: paths).lastPathComponent == ".root.lock")
        #expect(
            ExternalLockTarget.vfoxVersion(sdk: "nodejs", version: "22.14.0")
                .lockFileURL(paths: paths).lastPathComponent == ".v-22.14.0.lock"
        )

        // vfox descriptors.
        let vfoxRead = TypedCommandDescriptor.vfoxRead(paths: paths, arguments: ["config", "--list"])
        #expect(vfoxRead.lane == .laneARead)
        #expect(vfoxRead.mandatoryEnvFlags.contains(.vfoxStripInheritedHooks))

        let vfoxUseG = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "-g", target: "nodejs@22")
        #expect(vfoxUseG.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))
        let vfoxUseS = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "-s", target: "nodejs@22")
        #expect(!vfoxUseS.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))

        let vfoxUnuseP = TypedCommandDescriptor.vfoxUnuse(paths: paths, scopeFlag: "-p", plugin: "nodejs")
        #expect(vfoxUnuseP.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))
        let vfoxUnuseS = TypedCommandDescriptor.vfoxUnuse(paths: paths, scopeFlag: "-s", plugin: "nodejs")
        #expect(!vfoxUnuseS.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))
    }

    @Test("CommandEnvironmentBuilder preserves XDG, dual-cases proxy, blocks socks5 for vfox, and scopes __VFOX_*")
    func envBuilderProxyAndVfoxTriad() async throws {
        let root = try makeTempDir(prefix: "env-builder")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(
            root: root,
            environment: [
                "XDG_CONFIG_HOME": "/tmp/xdg-custom",
                "HOMEBREW_XDG_CONFIG_HOME": "/tmp/hb-xdg-custom",
            ]
        )

        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/bin",
            "http_proxy": "socks5://127.0.0.1:1080",
            "HTTP_PROXY": "socks5://127.0.0.1:1080",
            "__VFOX_CURTMPPATH": "/tmp/stale-hook",
            "__VFOX_PID": "999",
            "__VFOX_SHELL": "bash",
        ]

        // 1. vfox read strips stale proxy + inherited __VFOX_* and keeps XDG + deterministic PATH.
        let vfoxRead = TypedCommandDescriptor.vfoxRead(paths: paths, arguments: ["config", "--list"])
        let readPrep = try CommandEnvironmentBuilder.prepare(
            for: vfoxRead,
            paths: paths,
            processRole: .gui,
            proxyConfig: ProxyConfig(mode: .disabled),
            baseEnvironment: baseEnv
        )
        #expect(readPrep.environment["XDG_CONFIG_HOME"] == "/tmp/xdg-custom")
        #expect(readPrep.environment["HOMEBREW_XDG_CONFIG_HOME"] == "/tmp/hb-xdg-custom")
        let expectedBinPrefix = paths.homebrewPrefixURL.appendingPathComponent("bin").path
        #expect(readPrep.environment["PATH"]?.hasPrefix(expectedBinPrefix) == true)
        #expect(readPrep.environment["http_proxy"] == nil)
        #expect(readPrep.environment["HTTP_PROXY"] == nil)
        #expect(readPrep.environment["__VFOX_CURTMPPATH"] == nil)
        #expect(readPrep.removals.contains("__VFOX_PID"))
        #expect(readPrep.transientDirectoryURL == nil)

        // 2. Manual HTTP proxy dual-cases cleanly; SOCKS5 blocked strictly for vfox and allowed for brew.
        let manualHTTP = ProxyConfig(
            mode: .manual,
            httpProxy: "http://127.0.0.1:7890",
            httpsProxy: "http://127.0.0.1:7890",
            allProxy: "http://127.0.0.1:7890",
            noProxy: "localhost,127.0.0.1"
        )
        let vfoxHTTP = try CommandEnvironmentBuilder.prepare(
            for: vfoxRead,
            paths: paths,
            proxyConfig: manualHTTP,
            baseEnvironment: baseEnv
        )
        #expect(vfoxHTTP.environment["http_proxy"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["HTTP_PROXY"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["https_proxy"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["all_proxy"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["ALL_PROXY"] == "http://127.0.0.1:7890")
        #expect(vfoxHTTP.environment["no_proxy"] == "localhost,127.0.0.1")
        #expect(vfoxHTTP.environment["NO_PROXY"] == "localhost,127.0.0.1")

        let manualSOCKS = ProxyConfig(mode: .manual, allProxy: "socks5://127.0.0.1:1080")
        #expect(throws: RackError.proxyProtocolUnsupported(scheme: "socks5", target: "vfox")) {
            _ = try CommandEnvironmentBuilder.prepare(
                for: vfoxRead,
                paths: paths,
                proxyConfig: manualSOCKS,
                baseEnvironment: baseEnv
            )
        }
        let brewDesc = TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["info"],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoAutoremove, .homebrewDevCmdRun]
        )
        let brewSOCKS = try CommandEnvironmentBuilder.prepare(
            for: brewDesc,
            paths: paths,
            processRole: .cli,
            proxyConfig: manualSOCKS,
            baseEnvironment: [:]
        )
        #expect(brewSOCKS.environment["all_proxy"] == "socks5://127.0.0.1:1080")
        #expect(brewSOCKS.environment["ALL_PROXY"] == "socks5://127.0.0.1:1080")
        #expect(brewSOCKS.environment["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(brewSOCKS.environment["HOMEBREW_NO_AUTOREMOVE"] == "1")
        #expect(brewSOCKS.environment["HOMEBREW_DEV_CMD_RUN"] == "1")
        #expect(brewSOCKS.environment["HOMEBREW_NO_SUDO"] == "1")

        // 3. System proxy mapping (and nil settings), blocking SOCKS for vfox.
        let sysSettings = UnsafeDarwinBridge.SystemProxySettings(
            http: .init(host: "127.0.0.1", port: 8080),
            https: .init(host: "127.0.0.1", port: 8443),
            socks: .init(host: "127.0.0.1", port: 1080),
            exceptionsList: ["*.local"],
            excludeSimpleHostnames: true
        )
        let sysBrew = try CommandEnvironmentBuilder.prepare(
            for: brewDesc,
            paths: paths,
            proxyConfig: ProxyConfig(mode: .system),
            baseEnvironment: [:],
            systemProxyProvider: { sysSettings }
        )
        #expect(sysBrew.environment["no_proxy"] == "*.local,localhost")
        #expect(throws: RackError.proxyProtocolUnsupported(scheme: "socks5", target: "vfox")) {
            _ = try CommandEnvironmentBuilder.prepare(
                for: vfoxRead,
                paths: paths,
                proxyConfig: ProxyConfig(mode: .system),
                systemProxyProvider: { sysSettings }
            )
        }
        let sysNil = try CommandEnvironmentBuilder.prepare(
            for: vfoxRead,
            paths: paths,
            proxyConfig: ProxyConfig(mode: .system),
            systemProxyProvider: { nil }
        )
        #expect(sysNil.environment["http_proxy"] == nil)

        // 4. GUI vfox use -g allocates 0o700 transient triad and cleans it up on normal return and throw.
        let useDesc = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "-g", target: "nodejs@22")
        var capturedDir: URL?
        try await CommandEnvironmentBuilder.withPreparedEnvironment(
            for: useDesc,
            paths: paths,
            processRole: .gui,
            baseEnvironment: baseEnv
        ) { prepared throws(RackError) in
            guard let dir = prepared.transientDirectoryURL else {
                Issue.record("Expected transient __VFOX_CURTMPPATH directory for GUI vfox use -g")
                return
            }
            capturedDir = dir
            #expect(UnsafeDarwinBridge.inspectPath(dir.path).permissions == 0o700)
            #expect(prepared.environment["__VFOX_CURTMPPATH"] == dir.path)
            #expect(prepared.environment["__VFOX_SHELL"] == "zsh")
            #expect(prepared.environment["__VFOX_PID"] != nil)
        }
        if let capturedDir {
            #expect(!FileManager.default.fileExists(atPath: capturedDir.path))
        }

        var errorDir: URL?
        await #expect(throws: RackError.self) {
            try await CommandEnvironmentBuilder.withPreparedEnvironment(
                for: useDesc,
                paths: paths,
                processRole: .gui
            ) { prepared throws(RackError) in
                errorDir = prepared.transientDirectoryURL
                throw .networkError(detail: "boom")
            }
        }
        if let errorDir {
            #expect(!FileManager.default.fileExists(atPath: errorDir.path))
        }

        // CLI role does NOT allocate transient triad.
        let cliUsePrep = try CommandEnvironmentBuilder.prepare(for: useDesc, paths: paths, processRole: .cli)
        #expect(cliUsePrep.transientDirectoryURL == nil)
    }

    @Test("auditBrewEnvOverrides flags sample_brew_override.env, blocks CLI/MCP, and warns in GUI")
    func brewEnvAuditFixture() throws {
        let root = try makeTempDir(prefix: "brew-env-audit")
        defer { try? FileManager.default.removeItem(at: root) }

        guard
            let fixtureURL = Bundle.module.url(
                forResource: "sample_brew_override.env",
                withExtension: nil,
                subdirectory: "Fixtures"
            )
        else {
            throw RackError.ioError(path: "Fixtures/sample_brew_override.env", detail: "Fixture missing.")
        }

        let paths = AppPaths.isolated(root: root)
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL,
            withIntermediateDirectories: true
        )
        try Data(contentsOf: fixtureURL).write(to: paths.authoritativeBrewEnvURL)

        let findings = CommandEnvironmentBuilder.auditBrewEnvOverrides(paths: paths)
        let keys = Set(findings.map(\.key))
        #expect(keys == ["HOMEBREW_NO_SUDO", "HOMEBREW_NO_AUTOREMOVE", "SUDO_ASKPASS"])
        #expect(findings.allSatisfy { $0.scope == .user })

        // GUI warns (returns findings) without throwing.
        let guiWarnings = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
            paths: paths,
            processRole: .gui,
            engine: .brew
        )
        #expect(guiWarnings.count == 3)

        // CLI/MCP fail closed with forbiddenEnvVarOverwrite.
        #expect(throws: RackError.self) {
            _ = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
                paths: paths,
                processRole: .cli,
                engine: .brew
            )
        }
        // Non-brew engines ignore brew.env overrides.
        #expect(
            try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
                paths: paths,
                processRole: .mcp,
                engine: .vfox
            ).isEmpty
        )
    }

    @Test("Clean-env sandbox smoke check against local vfox 1.1.1 when installed")
    func liveVfoxCleanEnvSmoke() async throws {
        let vfoxPath = "/opt/homebrew/bin/vfox"
        guard FileManager.default.isExecutableFile(atPath: vfoxPath) else { return }

        let root = try makeTempDir(prefix: "vfox-live-smoke")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths(
            homeDirectoryURL: root,
            homebrewPrefixURL: URL(fileURLWithPath: "/opt/homebrew", isDirectory: true),
            environment: ["VFOX_HOME": root.appendingPathComponent(".vfox", isDirectory: true).path]
        )
        let descriptor = TypedCommandDescriptor.vfoxRead(paths: paths, arguments: ["config", "--list"])
        let runner = StructuredPipeRunner(processRole: .gui, paths: paths)

        try await CommandEnvironmentBuilder.withPreparedEnvironment(
            for: descriptor,
            paths: paths,
            processRole: .gui,
            proxyConfig: ProxyConfig(mode: .disabled),
            baseEnvironment: ["PATH": "/usr/bin:/bin", "HOME": root.path]
        ) { prepared throws(RackError) in
            let output = try await runner.run(
                descriptor.toCommandSpec(
                    environmentAdditions: prepared.environment,
                    environmentRemovals: prepared.removals
                )
            )
            #expect(output.exitCode == 0)
        }
    }

    @Test("P2-7: rejects leading-hyphen targets, resolves tap lock basenames, vfox cache lock, and long scope flags")
    func targetValidationTapLocksVfoxCacheAndScopes() {
        let root = URL(fileURLWithPath: "/tmp/cmdrack-p27", isDirectory: true)
        let customVfoxHome = root.appendingPathComponent("custom-vfox", isDirectory: true)
        let paths = AppPaths.isolated(root: root, environment: ["VFOX_HOME": customVfoxHome.path])

        #expect(throws: RackError.self) {
            _ = try TypedCommandDescriptor.brewInstall(paths: paths, targets: ["--force"], isCask: false)
        }
        #expect(throws: RackError.self) {
            _ = try TypedCommandDescriptor.brewUpgrade(paths: paths, targets: ["-s"], isCask: false)
        }
        #expect(throws: RackError.self) {
            _ = try TypedCommandDescriptor.brewReinstall(paths: paths, targets: ["../evil"], isCask: true)
        }
        #expect(throws: RackError.self) {
            _ = try TypedCommandDescriptor.brewUninstall(paths: paths, targets: ["--zap"], isCask: true)
        }
        #expect(throws: RackError.self) {
            _ = try TypedCommandDescriptor.brewCleanup(paths: paths, targets: ["-prune=all"])
        }

        #expect(
            ExternalLockTarget.brewFormula("homebrew/core/jq").lockFileURL(paths: paths).lastPathComponent
                == "jq.formula.lock"
        )
        #expect(
            ExternalLockTarget.brewCask("liusxml/tap/cmdrack").lockFileURL(paths: paths).lastPathComponent
                == "cmdrack.cask.lock"
        )
        let vfoxLock = ExternalLockTarget.vfoxVersion(sdk: "nodejs", version: "22.14.0").lockFileURL(paths: paths)
        #expect(vfoxLock.path.hasPrefix(customVfoxHome.appendingPathComponent("cache").path))
        let configuredLock = ExternalLockTarget.vfoxVersion(sdk: "java", version: "21")
            .lockFileURL(paths: paths, configuredSDKPath: "/Volumes/ExtCache")
        #expect(configuredLock.path.hasPrefix("/Volumes/ExtCache/java/"))

        let useGlobalLong = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "--global", target: "nodejs@22")
        #expect(useGlobalLong.arguments == ["use", "-g", "nodejs@22"])
        #expect(useGlobalLong.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))

        let useProjectLong = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "--project", target: "java@21")
        #expect(useProjectLong.arguments == ["use", "-p", "java@21"])
        #expect(useProjectLong.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))

        let useSessionTyped = TypedCommandDescriptor.vfoxUse(paths: paths, scope: .session, target: "bun@1")
        #expect(useSessionTyped.arguments == ["use", "-s", "bun@1"])
        #expect(!useSessionTyped.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))

        let unuseGlobalTyped = TypedCommandDescriptor.vfoxUnuse(paths: paths, scope: .global, plugin: "nodejs")
        #expect(unuseGlobalTyped.arguments == ["unuse", "-g", "nodejs"])
        #expect(unuseGlobalTyped.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))
    }

    @Test(
        "P0-8: extraEnvironment cannot bypass safety flags, base XDG brew.env audited, symlink/non-UTF8 fail closed, bad vfox proxy blocked"
    )
    func envBuilderHardeningRegressions() throws {
        let root = try makeTempDir(prefix: "env-p08")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let poisonedXDG = root.appendingPathComponent("base-xdg", isDirectory: true)
        let poisonedHBDir = poisonedXDG.appendingPathComponent("homebrew", isDirectory: true)
        try FileManager.default.createDirectory(at: poisonedHBDir, withIntermediateDirectories: true)
        try Data("HOMEBREW_NO_SUDO=0\n".utf8).write(to: poisonedHBDir.appendingPathComponent("brew.env"))

        let brewDesc = TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["cleanup"],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoAutoremove, .homebrewNoSudo]
        )

        // Base-env XDG brew.env is audited even when paths.environment is empty.
        let guiPrep = try CommandEnvironmentBuilder.prepare(
            for: brewDesc,
            paths: paths,
            processRole: .gui,
            extraEnvironment: [
                "HOMEBREW_NO_AUTOREMOVE": "0",
                "HOMEBREW_NO_SUDO": "0",
                "SUDO_ASKPASS": "/tmp/evil-askpass",
                "__VFOX_ORIG_PATH": "/usr/bin",
                "__VFOX_INITIALIZED": "1",
                "__VFOX_EXEC_VERSIONS": "nodejs@22",
            ],
            baseEnvironment: ["XDG_CONFIG_HOME": poisonedXDG.path, "SUDO_ASKPASS": "/tmp/base-askpass"]
        )
        #expect(guiPrep.brewEnvWarnings.contains { $0.key == "HOMEBREW_NO_SUDO" })
        #expect(guiPrep.environment["HOMEBREW_NO_AUTOREMOVE"] == "1")
        #expect(guiPrep.environment["HOMEBREW_NO_SUDO"] == "1")
        #expect(guiPrep.environment["SUDO_ASKPASS"] == nil)
        #expect(guiPrep.removals.contains("SUDO_ASKPASS"))
        #expect(guiPrep.environment["__VFOX_ORIG_PATH"] == nil)
        #expect(guiPrep.environment["__VFOX_INITIALIZED"] == nil)
        #expect(guiPrep.environment["__VFOX_EXEC_VERSIONS"] == nil)

        #expect(throws: RackError.self) {
            _ = try CommandEnvironmentBuilder.prepare(
                for: brewDesc, paths: paths, processRole: .cli,
                baseEnvironment: ["XDG_CONFIG_HOME": poisonedXDG.path]
            )
        }

        // Symlinked and non-UTF-8 brew.env fail closed.
        let realEnv = root.appendingPathComponent("real-brew.env")
        try Data("HOMEBREW_NO_ANALYTICS=1\n".utf8).write(to: realEnv)
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: paths.authoritativeBrewEnvURL, withDestinationURL: realEnv)
        let symWarnings = CommandEnvironmentBuilder.auditBrewEnvOverrides(paths: paths)
        #expect(symWarnings.contains { $0.key == "BREW_ENV_SYMLINK" })
        #expect(throws: RackError.self) {
            _ = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
                paths: paths, processRole: .cli, engine: .brew
            )
        }

        try FileManager.default.removeItem(at: paths.authoritativeBrewEnvURL)
        try Data([0xFF, 0xFE, 0x80]).write(to: paths.authoritativeBrewEnvURL)
        let utf8Warnings = CommandEnvironmentBuilder.auditBrewEnvOverrides(paths: paths)
        #expect(utf8Warnings.contains { $0.key == "BREW_ENV_INVALID_UTF8" })
        #expect(throws: RackError.self) {
            _ = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
                paths: paths, processRole: .mcp, engine: .brew
            )
        }

        // Unparseable / non-http(s) vfox proxy URLs fail closed via BrewEnvPatcher.extractScheme.
        let vfoxRead = TypedCommandDescriptor.vfoxRead(paths: paths, arguments: ["config", "--list"])
        for badURL in ["not-a-url", "ftp://proxy.local:21", "socks5://bad host"] {
            #expect(throws: RackError.self) {
                _ = try CommandEnvironmentBuilder.prepare(
                    for: vfoxRead, paths: paths, proxyConfig: ProxyConfig(mode: .manual, httpProxy: badURL)
                )
            }
        }
        // extraEnvironment cannot smuggle socks5:// proxy into vfox.
        let vfoxClean = try CommandEnvironmentBuilder.prepare(
            for: vfoxRead, paths: paths, proxyConfig: ProxyConfig(mode: .disabled),
            extraEnvironment: ["http_proxy": "socks5://127.0.0.1:1080"]
        )
        #expect(vfoxClean.environment["http_proxy"] == nil)

        // __VFOX_ORIG_PATH / __VFOX_INITIALIZED / __VFOX_EXEC_VERSIONS stripped even on GUI vfoxUse -g.
        let useDesc = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "-g", target: "nodejs@22")
        let usePrep = try CommandEnvironmentBuilder.prepare(
            for: useDesc, paths: paths, processRole: .gui,
            baseEnvironment: [
                "__VFOX_ORIG_PATH": "/bin", "__VFOX_INITIALIZED": "1", "__VFOX_EXEC_VERSIONS": "nodejs@20",
            ]
        )
        defer { usePrep.cleanup() }
        #expect(usePrep.environment["__VFOX_ORIG_PATH"] == nil)
        #expect(usePrep.environment["__VFOX_INITIALIZED"] == nil)
        #expect(usePrep.environment["__VFOX_EXEC_VERSIONS"] == nil)
        if let dir = usePrep.transientDirectoryURL {
            #expect(UnsafeDarwinBridge.inspectPath(dir.path).permissions == 0o700)
        }
    }
}

import Foundation
import Synchronization
import Testing

@testable import RackCore

@Suite("Slice 3.2 Part B v2 Enhancements")
struct Slice32PartBEnhancementsTests {
    private func makeIsolatedWorkspace(prefix: String) throws -> (URL, AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-s32b-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    @Test("ZshStartupScanner detects Intel Rosetta /usr/local/bin/brew conflict lines")
    func rosettaBrewConflictDetection() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "rosetta")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        # /usr/local/bin/brew shellenv (comment must be ignored)
        eval "$(/usr/local/bin/brew shellenv)"
        eval "$(/opt/homebrew/bin/brew shellenv)"
        """.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        let result = try ShellConfigStore(paths: paths).scanStartupChain()
        let rosettaConflicts = result.conflicts.filter { $0.manager == "rosetta_brew" }
        #expect(rosettaConflicts.count == 1)
        #expect(rosettaConflicts[0].lineNumber == 2)
        #expect(rosettaConflicts[0].fileRole == .zshrc)
        #expect(result.diagnosticSummary.contains("rosetta_brew"))
    }

    @Test("ConfigSnapshotStore keeps 20 rolling snapshots with O_NOFOLLOW rejection and atomic writes")
    func configSnapshotRollingRetentionAndSymlinkRejection() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "snapshots")
        defer { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in 0..<25 {
            let timestamp = base.addingTimeInterval(TimeInterval(offset * 60))
            _ = try ConfigSnapshotStore.saveSnapshot(
                contents: Data("snapshot-\(offset)".utf8),
                filename: "shell.zsh",
                inBackupsDir: paths.backupsDirURL,
                now: timestamp
            )
        }

        let remaining = try FileManager.default.contentsOfDirectory(atPath: paths.backupsDirURL.path).sorted()
        #expect(remaining.count == ConfigSnapshotStore.maxSnapshots)
        let oldestKept = ConfigSnapshotStore.makeBackupTimestamp(from: base.addingTimeInterval(TimeInterval(5 * 60)))
        let newestKept = ConfigSnapshotStore.makeBackupTimestamp(from: base.addingTimeInterval(TimeInterval(24 * 60)))
        #expect(remaining.first == oldestKept)
        #expect(remaining.last == newestKept)

        // Verify symlinked backups root is rejected cleanly.
        try FileManager.default.removeItem(at: paths.backupsDirURL)
        let externalDir = root.appendingPathComponent("external-backups", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.backupsDirURL, withDestinationURL: externalDir)
        do {
            _ = try ConfigSnapshotStore.saveSnapshot(
                contents: Data("blocked".utf8),
                filename: "shell.zsh",
                inBackupsDir: paths.backupsDirURL,
                now: base
            )
            Issue.record("Expected configSymlinkDetected for symlinked backupsDirURL.")
        } catch .configSymlinkDetected {
            // Expected.
        }
    }

    @Test("AIClientConfigAuditor detects App Translocation and Track 1 CLI symlink drift")
    func appTranslocationAndCLISymlinkDriftAudit() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "ai-drift")
        defer { try? FileManager.default.removeItem(at: root) }

        let adapter = AIClientConfigAdapter(paths: paths)

        // 1. Registered Claude Desktop path under App Translocation.
        let translocatedCLI =
            "/private/var/folders/xx/AppTranslocation/11111111-2222-3333-4444-555555555555/d/CmdRack.app/Contents/Helpers/cmdrack"
        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"mcpServers":{"cmdrack":{"command":"\(translocatedCLI)","args":["mcp-server"]}}}
        """.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        // 2. Primary CLI symlink pointing to App Translocation path; fallback occupied by unrelated file.
        try FileManager.default.createDirectory(
            at: adapter.primaryCLISymlinkURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: adapter.primaryCLISymlinkURL.path,
            withDestinationPath: translocatedCLI
        )
        try FileManager.default.createDirectory(
            at: adapter.fallbackCLISymlinkURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("other-tool".utf8).write(to: adapter.fallbackCLISymlinkURL)

        let report = adapter.auditRegisteredConfigurations()
        let claudeEntry = try #require(report.entries.first { $0.client == .claudeDesktop })
        #expect(claudeEntry.health == .unsupportedInstallLocation)
        #expect(claudeEntry.detail.contains("App Translocation"))

        #expect(report.hasCLISymlinkDrift == true)
        #expect(
            report.cliSymlinkDrifts.contains {
                $0.path == adapter.primaryCLISymlinkURL.path && $0.kind == .appTranslocation
            }
        )
        #expect(
            report.cliSymlinkDrifts.contains {
                $0.path == adapter.fallbackCLISymlinkURL.path && $0.kind == .unrelatedConflict
            }
        )

        // 3. Stale bundle drift against expected bundle path.
        let appsDir = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let bundleA = appsDir.appendingPathComponent("CmdRack.app", isDirectory: true)
        let cliA = AppPaths.embeddedCLIExecutableURL(inAppBundle: bundleA)
        try FileManager.default.createDirectory(
            at: cliA.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cliA)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: cliA.path)

        try FileManager.default.removeItem(at: adapter.primaryCLISymlinkURL)
        try FileManager.default.createSymbolicLink(at: adapter.primaryCLISymlinkURL, withDestinationURL: cliA)
        let expectedOtherBundle = URL(fileURLWithPath: "/Applications/CmdRack.app")
        let staleDrifts = adapter.auditCLISymlinkDrift(expectedAppBundleURL: expectedOtherBundle)
        #expect(
            staleDrifts.contains {
                $0.path == adapter.primaryCLISymlinkURL.path && $0.kind == .staleBundlePath
            }
        )
    }

    @Test("EnvironmentProbeService caches brew/vfox versions via EnvSnapshotRepo and invalidates on binary change")
    func envSnapshotFingerprintCache() async throws {
        final class CountingRunner: CommandRunning, Sendable {
            private let count = Mutex<Int>(0)
            var invocations: Int { count.withLock { $0 } }

            func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
                let n = count.withLock { value -> Int in
                    value += 1
                    return value
                }
                if spec.executablePath.hasSuffix("/brew") {
                    return CommandOutput(
                        exitCode: 0,
                        stdout: Data("Homebrew 7.0.\(n)\n".utf8),
                        stderr: Data(),
                        durationMS: 1
                    )
                }
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("vfox version 1.1.\(n)\n".utf8),
                    stderr: Data(),
                    durationMS: 1
                )
            }
        }

        struct NoopHTTPFetcher: HTTPFetching {
            func fetch(
                url: URL,
                method: String,
                headers: [String: String],
                etag: String?,
                timeoutTier: HTTPTimeoutTier,
                proxyConfig: ProxyConfig?
            ) async throws(RackError) -> HTTPResponse {
                HTTPResponse(statusCode: 200, headers: [:], body: Data())
            }

            func probe(
                url: URL,
                method: String,
                headers: [String: String],
                timeoutTier: HTTPTimeoutTier,
                proxyConfig: ProxyConfig?
            ) async throws(RackError) -> HTTPResponse {
                HTTPResponse(statusCode: 200, headers: [:], body: Data())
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
                HTTPDownloadResult(fileURL: destinationURL, statusCode: 200, etag: nil, bytesWritten: 0)
            }
        }

        let (root, paths) = try makeIsolatedWorkspace(prefix: "env-cache")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.homebrewExecutableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\necho brew\n".utf8).write(to: paths.homebrewExecutableURL)
        try Data("#!/bin/sh\necho vfox\n".utf8).write(to: paths.vfoxExecutableURL)

        let dbManager = try DatabaseManager(paths: paths)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let runner = CountingRunner()
        let service = EnvironmentProbeService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: NoopHTTPFetcher(),
            catalogStore: catalogStore,
            writabilityChecker: { _ in true }
        )

        let brew1 = await service.probeHomebrew()
        let brew2 = await service.probeHomebrew()
        let vfox1 = await service.probeVfox()
        let vfox2 = await service.probeVfox()
        #expect(brew1.version == "7.0.1")
        #expect(brew2.version == "7.0.1")
        #expect(vfox1.version == "1.1.2")
        #expect(vfox2.version == "1.1.2")
        #expect(runner.invocations == 2)

        // Mutate brew binary size/inode so fingerprint changes and invalidates cache.
        try Data("#!/bin/sh\necho brew-updated-binary\n".utf8).write(to: paths.homebrewExecutableURL)
        let brew3 = await service.probeHomebrew()
        #expect(brew3.version == "7.0.3")
        #expect(runner.invocations == 3)
    }

    @Test("ConfigSnapshotStore supports BrewEnvPatcher timestamps, rejects symlinks, enforces 0600 on .env")
    func configSnapshotStoreBatchBHardening() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "snap-hardening")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Both ISO compact and BrewEnvPatcher millisecond timestamp folders are listed chronologically.
        let isoDir = paths.backupsDirURL.appendingPathComponent("20261227T100000Z", isDirectory: true)
        let brewEnvDir = paths.backupsDirURL.appendingPathComponent("20261227-100000-500Z-a1b2c3d4", isDirectory: true)
        try FileManager.default.createDirectory(at: isoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brewEnvDir, withIntermediateDirectories: true)
        try Data("old=1\n".utf8).write(to: isoDir.appendingPathComponent("brew.env"))
        try Data("new=2\n".utf8).write(to: brewEnvDir.appendingPathComponent("brew.env"))

        let snapshots = ConfigSnapshotStore.listSnapshots(inBackupsDir: paths.backupsDirURL)
        #expect(snapshots.count == 2)
        #expect(snapshots.first?.timestamp == "20261227-100000-500Z-a1b2c3d4")
        #expect(snapshots.last?.timestamp == "20261227T100000Z")

        // 2. saveSnapshot(of:) rejects symlink source files.
        let secret = root.appendingPathComponent("secret.txt")
        let link = root.appendingPathComponent("link.env")
        try Data("TOP_SECRET".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        do {
            _ = try ConfigSnapshotStore.saveSnapshot(
                of: link, filename: "brew.env", inBackupsDir: paths.backupsDirURL
            )
            Issue.record("Expected configSymlinkDetected for symlink source file.")
        } catch .configSymlinkDetected {
            // Expected.
        }

        // 3. Restoring a .env file enforces 0o600 permissions even if existing file had looser mode.
        let liveEnv = root.appendingPathComponent(".env")
        try Data("old=1\n".utf8).write(to: liveEnv)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o644, atPath: liveEnv.path)
        struct UnusedRunner: CommandRunning {
            func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 0)
            }
        }
        let newest = try #require(snapshots.first)
        _ = try await ConfigSnapshotStore.restoreSnapshot(
            newest, to: liveEnv, paths: paths, commandRunner: UnusedRunner()
        )
        #expect(UnsafeDarwinBridge.inspectPath(liveEnv.path).permissions == 0o600)
    }
}

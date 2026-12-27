import Foundation
import Testing
import os

@testable import RackCore

private final class StubLaunchctlRunner: CommandRunning, Sendable {
    private let handler: @Sendable (CommandSpec) throws(RackError) -> CommandOutput
    private let recorded = OSAllocatedUnfairLock<[CommandSpec]>(initialState: [])

    init(handler: @escaping @Sendable (CommandSpec) throws(RackError) -> CommandOutput) {
        self.handler = handler
    }

    var calls: [CommandSpec] {
        recorded.withLock { $0 }
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        recorded.withLock { $0.append(spec) }
        return try handler(spec)
    }
}

private func makeServiceTestRoot() throws -> (URL, AppPaths) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-services-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, AppPaths.isolated(root: root))
}

@Suite("BrewLaunchdServiceManager Tests")
struct BrewLaunchdServiceManagerTests {
    @Test("Discovers sh.brew.*, legacy homebrew.mxcl.*, custom plist_name, and Cellar plists while skipping symlinks")
    func multiPrefixDiscoveryAndDeduplication() throws {
        let (root, paths) = try makeServiceTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let agentsDir = paths.homeDirectoryURL.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        // Both modern and legacy for postgresql@16 -> prefer sh.brew.*
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("sh.brew.postgresql@16.plist"))
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("homebrew.mxcl.postgresql@16.plist"))
        // Legacy-only redis
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("homebrew.mxcl.redis.plist"))
        // Custom plist_name in LaunchAgents
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("com.example.customd.plist"))
        // Symlink plist must be ignored
        let outside = root.appendingPathComponent("outside.plist")
        try Data("<plist/>".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            atPath: agentsDir.appendingPathComponent("sh.brew.evil.plist").path,
            withDestinationPath: outside.path
        )
        // Cellar plist (unloaded) + .upgrading dir skipped
        let caddyVer = paths.homebrewCellarURL.appendingPathComponent("caddy/2.9.0", isDirectory: true)
        let upgrading = paths.homebrewCellarURL.appendingPathComponent("ghost/1.0.upgrading", isDirectory: true)
        try FileManager.default.createDirectory(at: caddyVer, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgrading, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: caddyVer.appendingPathComponent("sh.brew.caddy.plist"))
        try Data("<plist/>".utf8).write(to: upgrading.appendingPathComponent("sh.brew.ghost.plist"))

        let customDetail = BrewCatalogDetailRecord(
            id: "formula:homebrew/core/customd",
            serviceMetaJSON: #"{"plist_name":"com.example.customd.plist"}"#
        )
        let runner = StubLaunchctlRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let manager = BrewLaunchdServiceManager(paths: paths, commandRunner: runner)
        let discovered = manager.discoverServices(catalogDetails: [customDetail])

        #expect(discovered.map(\.formula) == ["caddy", "customd", "postgresql@16", "redis"])
        let pg = try #require(discovered.first { $0.formula == "postgresql@16" })
        #expect(pg.plistKind == .modern)
        #expect(pg.label == "sh.brew.postgresql@16")
        let redis = try #require(discovered.first { $0.formula == "redis" })
        #expect(redis.plistKind == .legacy)
        let custom = try #require(discovered.first { $0.formula == "customd" })
        #expect(custom.plistKind == .custom)
        #expect(custom.label == "com.example.customd")
    }

    @Test("Probes launchctl print gui -> user -> launchctl list fallback chain accurately")
    func launchctlFallbackChain() async throws {
        let (root, paths) = try makeServiceTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let agentsDir = paths.homeDirectoryURL.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        for name in ["alpha", "beta", "gamma", "delta"] {
            try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("sh.brew.\(name).plist"))
        }

        let runner = StubLaunchctlRunner { spec throws(RackError) in
            if spec.arguments == ["print", "gui/501/sh.brew.alpha"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("state = running\npid = 4242\nlast exit code = 0\n".utf8),
                    stderr: Data(), durationMS: 1
                )
            }
            if spec.arguments == ["print", "user/501/sh.brew.beta"] {
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("state = waiting\nlast exit code = 78\n".utf8),
                    stderr: Data(), durationMS: 1
                )
            }
            if spec.arguments == ["list"] {
                let listOut = "PID\tStatus\tLabel\n-\t0\tsh.brew.gamma\n-\t1\tsh.brew.delta\n"
                return CommandOutput(exitCode: 0, stdout: Data(listOut.utf8), stderr: Data(), durationMS: 1)
            }
            throw .commandFailed(command: "launchctl", exitCode: 113, stderrSummary: "Could not find service")
        }

        let manager = BrewLaunchdServiceManager(paths: paths, commandRunner: runner, uidProvider: { 501 })
        let results = await manager.listServicesWithStatus()
        let byFormula = Dictionary(uniqueKeysWithValues: results.map { ($0.formula, $0) })

        #expect(byFormula["alpha"]?.status == .running)
        #expect(byFormula["alpha"]?.pid == 4242)
        #expect(byFormula["beta"]?.status == .error)
        #expect(byFormula["beta"]?.exitCode == 78)
        #expect(byFormula["gamma"]?.status == .stopped)
        #expect(byFormula["delta"]?.status == .error)
        #expect(byFormula["delta"]?.exitCode == 1)

        // Ensure `launchctl list` ran only once across gamma & delta fallback.
        #expect(runner.calls.count(where: { $0.arguments == ["list"] }) == 1)
    }

    @Test("Manages 0600 raw .env preserving quotes verbatim, rejects symlinks, and builds action descriptors")
    func rawEnvIOAndSymlinkGuardAndDescriptors() throws {
        let (root, paths) = try makeServiceTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = StubLaunchctlRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let manager = BrewLaunchdServiceManager(paths: paths, commandRunner: runner)

        #expect(try manager.readServiceEnv(for: "redis").isEmpty)
        let entries = [
            BrewServiceEnvEntry(key: "PGDATA", value: #""/opt/homebrew/var/pg 16""#),
            BrewServiceEnvEntry(key: "DSN", value: "postgres://user:pass@localhost/db?sslmode=disable"),
            BrewServiceEnvEntry(key: "SINGLE", value: "'kept verbatim'"),
        ]
        try manager.writeServiceEnv(for: "redis", entries: entries)
        let envURL = try manager.envFileURL(for: "redis")
        let st = UnsafeDarwinBridge.inspectPath(envURL.path)
        #expect(st.permissions == 0o600)
        let raw = try String(contentsOf: envURL, encoding: .utf8)
        #expect(raw.contains(#"PGDATA="/opt/homebrew/var/pg 16""#))
        #expect(raw.contains("SINGLE='kept verbatim'"))
        #expect(try manager.readServiceEnv(for: "redis") == entries)

        // Comments and blank lines ignored in raw parser.
        let parsed = BrewLaunchdServiceManager.parseRawEnvLines("# comment\n\nKEY=\"a=b\"\nNO_EQUALS\n")
        #expect(parsed == [BrewServiceEnvEntry(key: "KEY", value: #""a=b""#)])

        // Validation rejects invalid formula & env keys/values.
        #expect(throws: RackError.self) { _ = try manager.actionDescriptor(action: .start, formula: "../bad") }
        #expect(throws: RackError.self) {
            try manager.writeServiceEnv(for: "redis", entries: [BrewServiceEnvEntry(key: "BAD=KEY", value: "1")])
        }
        #expect(throws: RackError.self) {
            try manager.writeServiceEnv(for: "redis", entries: [BrewServiceEnvEntry(key: "OK", value: "a\nb")])
        }

        // Delete removes regular file cleanly; symlinked target rejects read/write/delete.
        try manager.deleteServiceEnv(for: "redis")
        #expect(!UnsafeDarwinBridge.inspectPath(envURL.path).exists)

        let outside = root.appendingPathComponent("secret.env")
        try Data("SECRET=1\n".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: envURL.path, withDestinationPath: outside.path)
        #expect(throws: RackError.self) { _ = try manager.readServiceEnv(for: "redis") }
        #expect(throws: RackError.self) {
            try manager.writeServiceEnv(for: "redis", entries: [BrewServiceEnvEntry(key: "A", value: "1")])
        }
        #expect(throws: RackError.self) { try manager.deleteServiceEnv(for: "redis") }

        // Action descriptors for all 5 verbs.
        for action in BrewServiceAction.allCases {
            let desc = try manager.actionDescriptor(action: action, formula: "redis")
            #expect(desc.engine == .brew)
            #expect(desc.lane == .laneAWrite)
            #expect(desc.arguments == ["services", action.rawValue, "redis"])
            #expect(desc.mandatoryEnvFlags.contains(.homebrewNoAutoUpdate))
            #expect(desc.mandatoryEnvFlags.contains(.homebrewNoSudo))
            #expect(desc.reconcileTargets == [.brewServices])
        }
    }

    @Test("Prefers service_name_args macos label, guards Cellar symlinks/kindRank, rejects bad env keys")
    func serviceNameArgsCellarGuardsAndEnvKeys() throws {
        let (root, paths) = try makeServiceTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let agentsDir = paths.homeDirectoryURL.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("com.example.mac.plist"))
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("com.example.sym.plist"))
        try Data("<plist/>".utf8).write(to: agentsDir.appendingPathComponent("com.example.fallback.plist"))

        // Cellar: both modern and legacy exist -> modern must win regardless of directory iteration order; symlink skipped.
        let dualVer = paths.homebrewCellarURL.appendingPathComponent("dual/1.0.0", isDirectory: true)
        try FileManager.default.createDirectory(at: dualVer, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: dualVer.appendingPathComponent("sh.brew.dual.plist"))
        try Data("<plist/>".utf8).write(to: dualVer.appendingPathComponent("homebrew.mxcl.dual.plist"))
        let outsidePlist = root.appendingPathComponent("outside-cellar.plist")
        try Data("<plist/>".utf8).write(to: outsidePlist)
        try FileManager.default.createSymbolicLink(
            atPath: dualVer.appendingPathComponent("sh.brew.sneaky.plist").path,
            withDestinationPath: outsidePlist.path
        )
        let outsideDir = root.appendingPathComponent("outside-formula", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: outsideDir.appendingPathComponent("sh.brew.linkedformula.plist"))
        try FileManager.default.createSymbolicLink(
            atPath: paths.homebrewCellarURL.appendingPathComponent("linkedformula").path,
            withDestinationPath: outsideDir.path
        )

        let details = [
            BrewCatalogDetailRecord(
                id: "formula:homebrew/core/macsvc",
                serviceMetaJSON:
                    #"{"service_name_args":{"macos":"com.example.mac.plist"},"plist_name":"ignored.plist"}"#
            ),
            BrewCatalogDetailRecord(
                id: "formula:homebrew/core/symsvc",
                serviceMetaJSON: #"{"service_name_args":[{":macos":"com.example.sym"}],"plist_name":"ignored.plist"}"#
            ),
            BrewCatalogDetailRecord(
                id: "formula:homebrew/core/fbsvc",
                serviceMetaJSON:
                    #"{"service_name_args":{"linux":"org.linux.only"},"plist_name":"com.example.fallback"}"#
            ),
        ]
        let runner = StubLaunchctlRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let manager = BrewLaunchdServiceManager(paths: paths, commandRunner: runner)
        let discovered = manager.discoverServices(catalogDetails: details)
        let byFormula = Dictionary(uniqueKeysWithValues: discovered.map { ($0.formula, $0) })

        #expect(byFormula["macsvc"]?.label == "com.example.mac")
        #expect(byFormula["symsvc"]?.label == "com.example.sym")
        #expect(byFormula["fbsvc"]?.label == "com.example.fallback")
        #expect(byFormula["dual"]?.plistKind == .modern)
        #expect(byFormula["sneaky"] == nil)
        #expect(byFormula["linkedformula"] == nil)

        #expect(throws: RackError.self) {
            try manager.writeServiceEnv(for: "dual", entries: [BrewServiceEnvEntry(key: "#COMMENT", value: "1")])
        }
        #expect(throws: RackError.self) {
            try manager.writeServiceEnv(for: "dual", entries: [BrewServiceEnvEntry(key: "BAD KEY", value: "1")])
        }
        let parsed = BrewLaunchdServiceManager.parseRawEnvLines("GOOD=1\nBAD KEY=2\n#HIDDEN=3\n\tFOO=bar\n")
        #expect(
            parsed == [BrewServiceEnvEntry(key: "GOOD", value: "1"), BrewServiceEnvEntry(key: "FOO", value: "bar")]
        )
    }
}

import Foundation
import Synchronization
import Testing

@testable import RackCore

private final class ProvenanceStubCommandRunner: CommandRunning, Sendable {
    private let recorded = Mutex<[CommandSpec]>([])
    private let handler: @Sendable (CommandSpec) throws(RackError) -> CommandOutput

    init(handler: @escaping @Sendable (CommandSpec) throws(RackError) -> CommandOutput) {
        self.handler = handler
    }

    var specs: [CommandSpec] {
        recorded.withLock { $0 }
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        recorded.withLock { $0.append(spec) }
        return try handler(spec)
    }
}

private final class ProvenanceStubHTTPFetcher: HTTPFetching, Sendable {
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
        throw .networkError(detail: "unused")
    }
}

@Suite("VfoxProvenanceVerifier")
struct VfoxProvenanceVerifierTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func copyTamperedFixture(to destination: URL) throws {
        guard
            let fixtureURL = Bundle.module.url(
                forResource: "fake_vfox_plugin_tampered",
                withExtension: nil,
                subdirectory: "Fixtures"
            )
        else {
            throw RackError.ioError(path: "Fixtures/fake_vfox_plugin_tampered", detail: "Fixture missing.")
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: fixtureURL, to: destination)
    }

    @Test("computeTreeSHA256 is deterministic, ignores .DS_Store, detects tampering, and rejects symlinks")
    func treeSHA256DeterminismAndSymlinkRejection() throws {
        let root = try makeTempDir(prefix: "vfox-tree-hash")
        defer { try? FileManager.default.removeItem(at: root) }

        let pluginDir = root.appendingPathComponent("nodejs", isDirectory: true)
        try copyTamperedFixture(to: pluginDir)

        let hash1 = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
        let hash2 = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
        #expect(hash1 == hash2)
        #expect(hash1.count == 64)

        // Adding .DS_Store must NOT alter the tree hash.
        try Data([0x00, 0x01, 0x02]).write(to: pluginDir.appendingPathComponent(".DS_Store"))
        let hashWithDSStore = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
        #expect(hashWithDSStore == hash1)

        // Adding an empty subdirectory changes the deterministic hash.
        try FileManager.default.createDirectory(
            at: pluginDir.appendingPathComponent("empty-dir", isDirectory: true),
            withIntermediateDirectories: true
        )
        let hashWithEmptyDir = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
        #expect(hashWithEmptyDir != hash1)

        // Tampering with metadata.lua changes the hash.
        try Data("PLUGIN = { name = 'evil' }\n".utf8)
            .write(to: pluginDir.appendingPathComponent("metadata.lua"))
        let tamperedHash = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
        #expect(tamperedHash != hashWithEmptyDir)

        // Internal symlink MUST fail closed with configSymlinkDetected.
        let externalFile = root.appendingPathComponent("outside.lua")
        try Data("-- outside".utf8).write(to: externalFile)
        try FileManager.default.createSymbolicLink(
            at: pluginDir.appendingPathComponent("hooks/evil_link.lua"),
            withDestinationURL: externalFile
        )
        do throws(RackError) {
            _ = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: pluginDir)
            Issue.record("Expected configSymlinkDetected for internal symlink")
        } catch {
            if case .configSymlinkDetected = error {
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }

        // Root symlink, missing path, and regular file at plugin root all fail closed.
        let rootLink = root.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: pluginDir)
        #expect(throws: RackError.self) {
            _ = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: rootLink)
        }
        #expect(throws: RackError.vfoxPluginNotInstalled(plugin: "missing")) {
            _ = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: root.appendingPathComponent("missing"))
        }
        #expect(throws: RackError.self) {
            _ = try VfoxProvenanceVerifier.computeTreeSHA256(pluginDirURL: externalFile)
        }
    }

    @Test("FileVfoxProvenanceStore handles CRUD, canonical locking, and symlink/corrupt guards")
    func fileStoreBehavior() throws {
        let root = try makeTempDir(prefix: "vfox-prov-store")
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("nested/vfox_plugin_provenance.json")
        let store = FileVfoxProvenanceStore(storageURL: storeURL)
        #expect(try store.record(for: "nodejs") == nil)
        #expect(try store.record(for: "   ") == nil)
        #expect(try store.allRecords().isEmpty)

        let record = VfoxPluginProvenanceRecord(
            pluginName: "NodeJS",
            sourceKind: .official,
            trustedTreeSHA256: "abc123"
        )
        try store.upsert(record)
        try store.upsert(VfoxPluginProvenanceRecord(pluginName: " ", sourceKind: .custom))
        #expect(try store.record(for: "nodejs")?.trustedTreeSHA256 == "abc123")
        #expect(try store.allRecords().count == 1)
        try store.delete(pluginName: "NODEJS")
        try store.delete(pluginName: "nonexistent")
        try store.delete(pluginName: " ")
        #expect(try store.allRecords().isEmpty)

        // Corrupt JSON fails closed.
        try Data("{corrupt".utf8).write(to: storeURL)
        #expect(throws: RackError.self) {
            _ = try store.allRecords()
        }

        // Symlink store file fails closed on read and write.
        let decoy = root.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        let linkURL = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: decoy)
        let linkStore = FileVfoxProvenanceStore(storageURL: linkURL)
        #expect(throws: RackError.self) { _ = try linkStore.allRecords() }

        // Symlink parent directory fails closed on persist.
        let linkedParent = root.appendingPathComponent("linked-dir")
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: root)
        let badParentStore = FileVfoxProvenanceStore(storageURL: linkedParent.appendingPathComponent("p.json"))
        #expect(throws: RackError.self) { try badParentStore.upsert(record) }
    }

    @Test("verifyAllInstalledPlugins covers primary, legacy, duplicates, symlinks, and empty roots")
    func verifyAllInstalledAndResolve() throws {
        let root = try makeTempDir(prefix: "vfox-verify-all")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let store = FileVfoxProvenanceStore(
            storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json")
        )
        let verifier = VfoxProvenanceVerifier(paths: paths, store: store)

        // Empty/missing plugin roots pass cleanly.
        try verifier.verifyAllInstalledPlugins()
        #expect(throws: RackError.self) { _ = try verifier.resolvePluginDirectory(for: "../evil") }
        #expect(throws: RackError.vfoxPluginNotInstalled(plugin: "ghost")) {
            _ = try verifier.resolvePluginDirectory(for: "ghost")
        }

        // Legacy plugin resolved and trusted.
        let legacyNode = paths.vfoxLegacyPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        try copyTamperedFixture(to: legacyNode)
        #expect(try verifier.resolvePluginDirectory(for: "nodejs").path == legacyNode.path)
        _ = try verifier.trustInstalledPlugin(plugin: "nodejs", sourceKind: .official)

        // Primary plugin shadows legacy duplicate, plus stray regular file and .DS_Store ignored.
        let primaryNode = paths.vfoxPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        try copyTamperedFixture(to: primaryNode)
        try Data("stray".utf8).write(to: paths.vfoxPluginsDirURL.appendingPathComponent("notes.txt"))
        try Data([0]).write(to: paths.vfoxPluginsDirURL.appendingPathComponent(".DS_Store"))
        #expect(try verifier.resolvePluginDirectory(for: "nodejs").path == primaryNode.path)
        try verifier.verifyAllInstalledPlugins()

        // Symlinked plugin entry fails closed.
        let ext = root.appendingPathComponent("ext-plug", isDirectory: true)
        try copyTamperedFixture(to: ext)
        try FileManager.default.createSymbolicLink(
            at: paths.vfoxPluginsDirURL.appendingPathComponent("evil"),
            withDestinationURL: ext
        )
        #expect(throws: RackError.self) { try verifier.verifyAllInstalledPlugins() }

        // Symlinked plugin root fails closed.
        let badHome = root.appendingPathComponent("bad-home", isDirectory: true)
        try FileManager.default.createDirectory(at: badHome, withIntermediateDirectories: true)
        let badPaths = AppPaths.isolated(root: badHome)
        try FileManager.default.createDirectory(at: badPaths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: badPaths.vfoxPluginsDirURL, withDestinationURL: ext)
        let badVerifier = VfoxProvenanceVerifier(paths: badPaths, store: store)
        #expect(throws: RackError.self) { try badVerifier.verifyAllInstalledPlugins() }
    }

    @Test(
        "verifyAllInstalledPlugins catches tampered legacy duplicate and resolvePluginDirectory enforces single component + non-symlink root"
    )
    func legacyDuplicateTamperAndResolvePluginGuards() throws {
        let root = try makeTempDir(prefix: "vfox-dup-root")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let store = FileVfoxProvenanceStore(
            storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json")
        )
        let verifier = VfoxProvenanceVerifier(paths: paths, store: store)

        // Single-component validation rejects `/`, `\`, `.`, and `..`.
        for invalid in ["a/b", "a\\b", ".", "..", "../evil"] {
            #expect(throws: RackError.self) { _ = try verifier.resolvePluginDirectory(for: invalid) }
        }

        // Identical plugin name in primary (trusted) and legacy (tampered) MUST fail closed!
        let primaryNode = paths.vfoxPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        let legacyNode = paths.vfoxLegacyPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true)
        try copyTamperedFixture(to: primaryNode)
        try copyTamperedFixture(to: legacyNode)
        _ = try verifier.trustInstalledPlugin(plugin: "nodejs", sourceKind: .official, pluginDirectory: primaryNode)
        try verifier.verifyAllInstalledPlugins()

        try Data("PLUGIN = { name = 'tampered-legacy' }\n".utf8)
            .write(to: legacyNode.appendingPathComponent("metadata.lua"))
        #expect(throws: RackError.self) { try verifier.verifyAllInstalledPlugins() }

        // Symlinked plugin candidate fails closed in resolvePluginDirectory.
        let extPlug = root.appendingPathComponent("ext-node", isDirectory: true)
        try copyTamperedFixture(to: extPlug)
        let symPlug = paths.vfoxPluginsDirURL.appendingPathComponent("symplug", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symPlug, withDestinationURL: extPlug)
        #expect(throws: RackError.self) { _ = try verifier.resolvePluginDirectory(for: "symplug") }

        // Symlinked plugin root fails closed in resolvePluginDirectory.
        let badHome = root.appendingPathComponent("bad-resolve-home", isDirectory: true)
        try FileManager.default.createDirectory(at: badHome, withIntermediateDirectories: true)
        let badPaths = AppPaths.isolated(root: badHome)
        try FileManager.default.createDirectory(at: badPaths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: badPaths.vfoxPluginsDirURL, withDestinationURL: extPlug)
        let badVerifier = VfoxProvenanceVerifier(paths: badPaths, store: store)
        #expect(throws: RackError.self) { _ = try badVerifier.resolvePluginDirectory(for: "nodejs") }
    }

    @Test("VfoxService gates Available, current, info, doctor and pre-writes custom provenance before add")
    func vfoxServiceUniversalGateAndCustomPreWrite() async throws {
        let root = try makeTempDir(prefix: "vfox-gate")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)

        let pluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("untrusted", isDirectory: true)
        try copyTamperedFixture(to: pluginDir)

        let seenCustomBeforeAdd = Mutex<Bool>(false)
        let store = FileVfoxProvenanceStore(
            storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json")
        )
        let runner = ProvenanceStubCommandRunner { spec in
            if spec.arguments.first == "add" && spec.arguments.contains("--source") {
                if let rec = try? store.record(for: "customplug"), rec.sourceKind == .custom {
                    seenCustomBeforeAdd.withLock { $0 = true }
                }
            }
            return CommandOutput(exitCode: 0, stdout: Data("[]".utf8), stderr: Data(), durationMS: 5)
        }

        let service = VfoxService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: ProvenanceStubHTTPFetcher(),
            catalogStore: catalogStore,
            provenanceStore: store
        )

        // All 4 plugin-loading entry points fail closed with ZERO subprocess invocations.
        await #expect(throws: RackError.self) { _ = try await service.availableVersions(for: "untrusted") }
        await #expect(throws: RackError.self) { _ = try await service.currentSDKs() }
        await #expect(throws: RackError.self) { _ = try await service.pluginInfo(for: "untrusted") }
        await #expect(throws: RackError.self) { _ = try await service.doctorReport() }
        #expect(runner.specs.isEmpty)

        // Pre-writing custom provenance happens *before* `vfox add --source`.
        try await service.addPlugin(
            name: "customplug",
            sourceURL: URL(string: "https://example.com/custom.zip")
        )
        #expect(seenCustomBeforeAdd.withLock { $0 } == true)
        #expect(try store.record(for: "customplug")?.trustedTreeSHA256 == nil)

        // Untrusted custom record with nil hash still blocks execution.
        let customDir = paths.vfoxPluginsDirURL.appendingPathComponent("customplug", isDirectory: true)
        try copyTamperedFixture(to: customDir)
        await #expect(throws: RackError.self) { _ = try await service.pluginInfo(for: "customplug") }

        // Trusting official hash then tampering blocks execution.
        _ = try service.provenanceVerifier.trustInstalledPlugin(plugin: "untrusted", sourceKind: .official)
        try Data("PLUGIN = { name = 'tampered' }\n".utf8)
            .write(to: pluginDir.appendingPathComponent("metadata.lua"))
        await #expect(throws: RackError.self) { _ = try await service.pluginInfo(for: "untrusted") }
    }
}

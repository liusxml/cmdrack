import Foundation
import Testing

@testable import RackCore

@Suite("VfoxAdvancedWorkflows")
struct VfoxAdvancedWorkflowsTests {
    private func makeWorkspace(_ prefix: String) throws -> (URL, AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-vfox-adv-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    @Test("Builds --as, alias set/unset, env --cleanup, and manual link descriptors safely")
    func commandDescriptors() throws {
        let (root, paths) = try makeWorkspace("desc")
        defer { try? FileManager.default.removeItem(at: root) }

        let workflows = VfoxAdvancedWorkflows(paths: paths)
        let installAlias = try workflows.installWithAliasDescriptor(plugin: "java", version: "21.0.5", alias: "lts21")
        #expect(installAlias.arguments == ["install", "java@21.0.5", "--as", "lts21"])
        #expect(installAlias.mandatoryEnvFlags.contains(.vfoxTransientHookTriad))

        let aliasSet = try workflows.aliasSetDescriptor(plugin: "java", alias: "lts21", version: "21.0.5")
        #expect(aliasSet.arguments == ["alias", "set", "java", "lts21", "21.0.5"])

        let aliasUnset = try workflows.aliasUnsetDescriptor(plugin: "java", alias: "lts21")
        #expect(aliasUnset.arguments == ["alias", "unset", "java", "lts21"])

        let cleanup = workflows.envCleanupDescriptor()
        #expect(cleanup.arguments == ["env", "--cleanup"])

        let manual = try workflows.manualLinkDescriptor(
            plugin: "java", version: "21.0.5", targetPath: "/Library/Java/JavaVirtualMachines/temurin-21.jdk"
        )
        #expect(
            manual.arguments == [
                "link", "java@21.0.5", "/Library/Java/JavaVirtualMachines/temurin-21.jdk",
            ]
        )

        do {
            _ = try workflows.installWithAliasDescriptor(plugin: "--evil", version: "1.0", alias: "a")
            Issue.record("Expected validation error for flag-like plugin name.")
        } catch .commandFailed {
            // Expected.
        }
        do {
            _ = try workflows.manualLinkDescriptor(plugin: "java", version: "21", targetPath: "--flag")
            Issue.record("Expected validation error for flag-like manual link path.")
        } catch .commandFailed {
            // Expected.
        }
    }

    @Test("Checks hooks/detect.lua before vfox link --detect --yes and falls back to manual path")
    func detectAndLinkPreflight() throws {
        let (root, paths) = try makeWorkspace("detect")
        defer { try? FileManager.default.removeItem(at: root) }

        let workflows = VfoxAdvancedWorkflows(paths: paths)
        let pluginDir = root.appendingPathComponent("plugin-java", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)

        // Missing hooks/detect.lua -> manual fallback.
        let missing = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: pluginDir)
        guard case let .requiresManualPath(missingPlugin, _) = missing else {
            Issue.record("Expected requiresManualPath when hooks/detect.lua is missing.")
            return
        }
        #expect(missingPlugin == "java")

        // Present non-symlink hooks/detect.lua -> ready descriptor.
        let hookURL = pluginDir.appendingPathComponent("hooks/detect.lua")
        try FileManager.default.createDirectory(
            at: hookURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("return {}".utf8).write(to: hookURL)

        let ready = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: pluginDir)
        guard case let .ready(descriptor) = ready else {
            Issue.record("Expected ready descriptor when hooks/detect.lua exists.")
            return
        }
        #expect(descriptor.arguments == ["link", "--detect", "--yes", "java"])

        // Invalid multi-component plugin name must throw.
        #expect(throws: RackError.self) {
            _ = try workflows.detectAndLinkPlan(plugin: "a/b", pluginDir: pluginDir)
        }
        #expect(throws: RackError.self) {
            _ = try workflows.detectAndLinkPlan(plugin: ".", pluginDir: pluginDir)
        }

        // Provenance verifier gates detectAndLinkPlan when supplied (target + all installed plugins).
        let store = FileVfoxProvenanceStore(
            storageURL: paths.cachesDirURL.appendingPathComponent("provenance.json", isDirectory: false)
        )
        let verifier = VfoxProvenanceVerifier(paths: paths, store: store)
        #expect(throws: RackError.self) {
            _ = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: pluginDir, provenanceVerifier: verifier)
        }
        _ = try verifier.trustInstalledPlugin(plugin: "java", sourceKind: .official, pluginDirectory: pluginDir)
        guard
            case .ready = try workflows.detectAndLinkPlan(
                plugin: "java", pluginDir: pluginDir, provenanceVerifier: verifier
            )
        else {
            Issue.record("Expected ready descriptor when plugin provenance is verified.")
            return
        }
        let untrustedSibling = paths.vfoxPluginsDirURL.appendingPathComponent("evil", isDirectory: true)
        try FileManager.default.createDirectory(at: untrustedSibling, withIntermediateDirectories: true)
        try Data("PLUGIN = { name = 'evil' }\n".utf8).write(to: untrustedSibling.appendingPathComponent("metadata.lua"))
        #expect(throws: RackError.self) {
            _ = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: pluginDir, provenanceVerifier: verifier)
        }

        // Symlinked detect.lua must fall back to manual.
        let target = root.appendingPathComponent("real-detect.lua")
        try Data("return {}".utf8).write(to: target)
        try FileManager.default.removeItem(at: hookURL)
        try FileManager.default.createSymbolicLink(at: hookURL, withDestinationURL: target)
        let symlinkOutcome = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: pluginDir)
        if case .ready = symlinkOutcome {
            Issue.record("Expected symlinked hooks/detect.lua to fall back to manual.")
        }

        // Symlinked pluginDir and hooks dir must fall back to manual.
        let linkedPluginDir = root.appendingPathComponent("linked-plugin-java", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedPluginDir, withDestinationURL: pluginDir)
        if case .ready = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: linkedPluginDir) {
            Issue.record("Expected symlinked pluginDir to fall back to manual.")
        }
        let realHooks = root.appendingPathComponent("real-hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: realHooks, withIntermediateDirectories: true)
        try Data("return {}".utf8).write(to: realHooks.appendingPathComponent("detect.lua"))
        let symHooksPlugin = root.appendingPathComponent("plugin-sym-hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: symHooksPlugin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symHooksPlugin.appendingPathComponent("hooks"), withDestinationURL: realHooks
        )
        if case .ready = try workflows.detectAndLinkPlan(plugin: "java", pluginDir: symHooksPlugin) {
            Issue.record("Expected symlinked hooks directory to fall back to manual.")
        }
    }

    @Test("Parses vfox alias list stripping ANSI escapes and empty-state prose")
    func parseAliasListOutput() {
        #expect(VfoxAdvancedWorkflows.parseAliasListOutput("No aliases configured.\n").isEmpty)
        #expect(VfoxAdvancedWorkflows.parseAliasListOutput("\u{001B}[33mNo alias found\u{001B}[0m").isEmpty)
        #expect(VfoxAdvancedWorkflows.parseAliasListOutput("None\n").isEmpty)
        #expect(VfoxAdvancedWorkflows.parseAliasListOutput("none.\n").isEmpty)

        let raw = """
            \u{001B}[32mlts\u{001B}[0m -> 22.14.0
            legacy = 18.20.4
            work: 20.11.0
            none-prod -> 21.0.0
            canonenv = 3.12.0
            # comment line
            alt 16.20.2
            """
        let parsed = VfoxAdvancedWorkflows.parseAliasListOutput(raw)
        #expect(
            parsed == [
                "lts": "22.14.0", "legacy": "18.20.4", "work": "20.11.0",
                "none-prod": "21.0.0", "canonenv": "3.12.0", "alt": "16.20.2",
            ]
        )
    }

    @Test("Enforces >= 1.5x free space for SDK migration and defers TCC-protected recent projects")
    func sdkMigrationPreflightAndTCC() throws {
        let (root, paths) = try makeWorkspace("migrate")
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceDir = root.appendingPathComponent("source-sdks", isDirectory: true)
        let destDir = root.appendingPathComponent("dest-sdks", isDirectory: true)
        let localProject = root.appendingPathComponent("code/my-app", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localProject, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: localProject.appendingPathComponent(".vfox"),
            withDestinationURL: sourceDir
        )

        let desktopProject = paths.homeDirectoryURL.appendingPathComponent("Desktop/secret-proj").path
        let docsProject = paths.homeDirectoryURL.appendingPathComponent("Documents/work-proj").path
        let missingProject = root.appendingPathComponent("code/missing").path

        // Insufficient space: 100 bytes source needs 150 bytes; offer 149 -> throws ioError.
        let lowSpace = VfoxAdvancedWorkflows(
            paths: paths,
            volumeInspector: { _ in
                UnsafeDarwinBridge.MountedVolumeInfo(mountPoint: "/", isOnRootVolume: true, availableBytes: 149)
            },
            directorySizeMeasurer: { _ in 100 }
        )
        do {
            _ = try lowSpace.preflightMigrateSDKPath(
                sourceDir: sourceDir, destinationDir: destDir, recentProjects: [desktopProject]
            )
            Issue.record("Expected ioError when free space < 1.5x source size.")
        } catch .ioError {
            // Expected.
        }

        // Exact 1.5x space (150 bytes) succeeds; TCC projects marked deferred without scanning.
        let okSpace = VfoxAdvancedWorkflows(
            paths: paths,
            volumeInspector: { _ in
                UnsafeDarwinBridge.MountedVolumeInfo(mountPoint: "/", isOnRootVolume: true, availableBytes: 150)
            },
            directorySizeMeasurer: { _ in 100 }
        )
        let preflight = try okSpace.preflightMigrateSDKPath(
            sourceDir: sourceDir,
            destinationDir: destDir,
            recentProjects: [desktopProject, docsProject, localProject.path, missingProject]
        )
        #expect(preflight.sourceAllocatedBytes == 100)
        #expect(preflight.requiredFreeBytes == 150)
        #expect(preflight.hasSufficientSpace == true)

        let notesByPath = Dictionary(uniqueKeysWithValues: preflight.projectNotes.map { ($0.projectPath, $0) })
        #expect(notesByPath[desktopProject]?.status == .deferredTCCRequiresUserClick)
        #expect(notesByPath[docsProject]?.status == .deferredTCCRequiresUserClick)
        #expect(notesByPath[localProject.path]?.status == .inspectableLocal)
        #expect(notesByPath[localProject.path]?.hasDanglingVfoxLink == true)
        #expect(notesByPath[missingProject]?.status == .missingDirectory)

        // Overflow-safe 1.5x calculation rejects UInt64.max without trapping or wrapping.
        for hugeSize in [UInt64.max, UInt64.max - 1] {
            let overflowWorkflow = VfoxAdvancedWorkflows(
                paths: paths,
                volumeInspector: { _ in
                    UnsafeDarwinBridge.MountedVolumeInfo(mountPoint: "/", isOnRootVolume: true, availableBytes: .max)
                },
                directorySizeMeasurer: { _ in hugeSize }
            )
            #expect(throws: RackError.self) {
                _ = try overflowWorkflow.preflightMigrateSDKPath(
                    sourceDir: sourceDir, destinationDir: destDir, recentProjects: []
                )
            }
        }

        // Tilde path expands before TCC guard, and .vfox/sdks/* symlinks (absolute & relative) are inspected.
        let sdkLinkProject = root.appendingPathComponent("code/sdk-link-app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sdkLinkProject.appendingPathComponent(".vfox/sdks", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: sdkLinkProject.appendingPathComponent(".vfox/sdks/nodejs"),
            withDestinationURL: sourceDir.appendingPathComponent("nodejs/v-22.14.0", isDirectory: true)
        )
        let relSdkLinkProject = root.appendingPathComponent("code/rel-sdk-link-app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: relSdkLinkProject.appendingPathComponent(".vfox/sdks", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: relSdkLinkProject.appendingPathComponent(".vfox/sdks/python").path,
            withDestinationPath: "../../../../source-sdks/python/v-3.13.2"
        )
        let tildeDesktop = "~/Desktop/tilde-secret"
        let expandedDesktop = paths.homeDirectoryURL.appendingPathComponent("Desktop/tilde-secret").path
        let extraPreflight = try okSpace.preflightMigrateSDKPath(
            sourceDir: sourceDir,
            destinationDir: destDir,
            recentProjects: [tildeDesktop, sdkLinkProject.path, relSdkLinkProject.path]
        )
        let extraNotes = Dictionary(uniqueKeysWithValues: extraPreflight.projectNotes.map { ($0.projectPath, $0) })
        #expect(extraNotes[expandedDesktop]?.status == .deferredTCCRequiresUserClick)
        #expect(extraNotes[sdkLinkProject.path]?.hasDanglingVfoxLink == true)
        #expect(extraNotes[relSdkLinkProject.path]?.hasDanglingVfoxLink == true)
    }

    @Test("Freezes cached vfox_installed_sdks and emits volumeDisconnected when external SDK volume is offline")
    func disconnectedExternalVolumeFreeze() async throws {
        let (root, paths) = try makeWorkspace("offline-vol")
        defer { try? FileManager.default.removeItem(at: root) }

        let offlinePath = "/Volumes/CmdRackOfflineTest-\(UUID().uuidString)/vfox-cache"
        try FileManager.default.createDirectory(
            at: paths.vfoxConfigFileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "storage:\n  sdkPath: \"\(offlinePath)\"\n".write(
            to: paths.vfoxConfigFileURL, atomically: true, encoding: .utf8
        )

        let dbManager = try DatabaseManager(paths: paths)
        let repo = VfoxSnapshotRepo(databaseManager: dbManager)
        let existing = [VfoxInstalledSDKRecord(sdk: "nodejs", version: "22.14.0", scope: "global", path: offlinePath)]
        try repo.replaceInstalledSDKs(existing)

        let scanner = VfoxDiskInventoryScanner(paths: paths, volumeOnlineChecker: { _ in false })
        let snapshot = try scanner.scanAndPersist(snapshotRepo: repo)
        #expect(snapshot.isVolumeDisconnected == true)
        #expect(snapshot.sdkRecords.isEmpty)
        // Existing cached SDK records MUST remain frozen & untouched!
        let preserved = try repo.listInstalledSDKs()
        #expect(preserved == existing)

        // FileSystemWatcher emits .volumeDisconnected for offline configured storage.sdkPath.
        let bus = RackEventBus()
        let stream = await bus.subscribeRackEvents()
        let watcher = FileSystemWatcher(paths: paths, eventBus: bus, volumeOnlineChecker: { _ in false })
        await watcher.triggerWakeOrMountReconcile(reason: "did_wake")

        var observedDisconnected: [String] = []
        for await event in stream {
            if case let .volumeDisconnected(paths, _) = event {
                observedDisconnected = paths
                break
            }
        }
        #expect(observedDisconnected.contains(offlinePath))
    }
}

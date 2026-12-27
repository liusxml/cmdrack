import Dispatch
import Foundation
import Testing

@testable import RackCore

@Suite("VfoxDiskInventoryScanner (Pure Swift, Zero Lua)")
struct VfoxDiskInventoryScannerTests {
    private static func isRunningUnderThreadSanitizer() -> Bool {
        DispatchQueue.global(qos: .userInitiated).sync {
            Thread.callStackSymbols.contains { $0.localizedCaseInsensitiveContains("tsan") }
        }
    }

    private func makeIsolatedRoot(prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-vfox-disk-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test(
        "Honors VFOX_HOME, storage.sdkPath relocating cache only, fixed ~/.vfox/sdks, and persists vfox_installed_sdks")
    func pathInvariantsAndSnapshotPersistence() throws {
        let root = try makeIsolatedRoot(prefix: "invariants")
        defer { try? FileManager.default.removeItem(at: root) }

        let customVfoxHome = root.appendingPathComponent("alt-vfox-home", isDirectory: true)
        let customSDKCache = root.appendingPathComponent("external-sdk-cache", isDirectory: true)
        let paths = AppPaths.isolated(root: root, environment: ["VFOX_HOME": customVfoxHome.path])
        let fm = FileManager.default

        // Write fixed $HOME/.vfox/config.yaml pointing storage.sdkPath to external-sdk-cache.
        try fm.createDirectory(at: paths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        try Data(
            """
            # user comment
            storage:
              sdkPath: "\(customSDKCache.path)" # inline comment
            registry:
              address: https://version-fox.github.io/vfox-plugins
            """.utf8
        ).write(to: paths.vfoxConfigFileURL)

        // Primary ($VFOX_HOME/plugin) and legacy (~/.version-fox/plugin) plugins + symlinked plugin (ignored).
        try fm.createDirectory(
            at: paths.vfoxPluginsDirURL.appendingPathComponent("nodejs", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(
            at: paths.vfoxLegacyPluginsDirURL.appendingPathComponent("java", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fm.createSymbolicLink(
            at: paths.vfoxPluginsDirURL.appendingPathComponent("evil-plugin"),
            withDestinationURL: root
        )

        // Installed SDKs inside relocated storage.sdkPath (v-<version> directories).
        let node22 = customSDKCache.appendingPathComponent("nodejs/v-22.14.0", isDirectory: true)
        let node20 = customSDKCache.appendingPathComponent("nodejs/v-20.18.0", isDirectory: true)
        let java21 = customSDKCache.appendingPathComponent("java/v-21.0.5", isDirectory: true)
        try fm.createDirectory(at: node22, withIntermediateDirectories: true)
        try fm.createDirectory(at: node20, withIntermediateDirectories: true)
        try fm.createDirectory(at: java21, withIntermediateDirectories: true)

        // Fixed $HOME/.vfox/sdks/nodejs -> node22 (global active symlink).
        let sdksDir = paths.vfoxConfigRootDirURL.appendingPathComponent("sdks", isDirectory: true)
        try fm.createDirectory(at: sdksDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: sdksDir.appendingPathComponent("nodejs"),
            withDestinationURL: node22
        )

        // Non-TCC project directory with .vfox.toml binding nodejs = "20.18.0".
        let projectDir = root.appendingPathComponent("work/my-app", isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try Data("[tools]\nnodejs = \"20.18.0\"\n".utf8).write(to: projectDir.appendingPathComponent(".vfox.toml"))

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let snapshotRepo = VfoxSnapshotRepo(databaseManager: dbManager)

        let scanner = VfoxDiskInventoryScanner(paths: paths)
        let snapshot = try scanner.scanAndPersist(snapshotRepo: snapshotRepo, projectDirectory: projectDir)

        #expect(snapshot.installedPlugins == ["java", "nodejs"])
        #expect(snapshot.cacheRootURL.standardizedFileURL.path == customSDKCache.standardizedFileURL.path)
        #expect(snapshot.sdksRootURL.standardizedFileURL.path == sdksDir.standardizedFileURL.path)
        #expect(snapshot.skippedTCCProjectPath == nil)
        #expect(snapshot.projectBindings == ["nodejs": "20.18.0"])

        let persisted = try snapshotRepo.listInstalledSDKs()
        #expect(persisted.count == 3)
        #expect(persisted.first { $0.sdk == "nodejs" && $0.version == "20.18.0" }?.scope == "project")
        #expect(persisted.first { $0.sdk == "nodejs" && $0.version == "22.14.0" }?.scope == "global")
        #expect(persisted.first { $0.sdk == "java" && $0.version == "21.0.5" }?.scope == nil)
    }

    @Test("Strictly skips TCC-protected project paths and parses .tool-versions fallback")
    func tccProtectionAndToolVersions() throws {
        let root = try makeIsolatedRoot(prefix: "tcc")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let scanner = VfoxDiskInventoryScanner(paths: paths)

        for rel in [
            "Desktop/proj", "Documents/repo", "Downloads/tmp", "Library/Mobile Documents/x", "Library/CloudStorage/y",
        ] {
            let tccDir = root.appendingPathComponent(rel, isDirectory: true)
            try FileManager.default.createDirectory(at: tccDir, withIntermediateDirectories: true)
            try Data("[tools]\nnodejs = \"22.0.0\"\n".utf8).write(to: tccDir.appendingPathComponent(".vfox.toml"))
            let snapshot = scanner.scan(projectDirectory: tccDir)
            #expect(snapshot.skippedTCCProjectPath != nil)
            #expect(snapshot.projectBindings.isEmpty)
        }

        // Legacy .tool-versions in safe non-TCC project directory works.
        let safeProject = root.appendingPathComponent("code/legacy-app", isDirectory: true)
        try FileManager.default.createDirectory(at: safeProject, withIntermediateDirectories: true)
        try Data("nodejs 22.14.0\npython 3.13.2 # comment\n".utf8)
            .write(to: safeProject.appendingPathComponent(".tool-versions"))
        let safeSnap = scanner.scan(projectDirectory: safeProject)
        #expect(safeSnap.skippedTCCProjectPath == nil)
        #expect(safeSnap.projectBindings == ["nodejs": "22.14.0", "python": "3.13.2"])

        // Quoted keys in .vfox.toml are unquoted cleanly.
        let quotedProject = root.appendingPathComponent("code/quoted-toml", isDirectory: true)
        try FileManager.default.createDirectory(at: quotedProject, withIntermediateDirectories: true)
        try Data("[tools]\n\"nodejs\" = \"22.0.0\"\n'python' = '3.12.8'\n".utf8)
            .write(to: quotedProject.appendingPathComponent(".vfox.toml"))
        let quotedSnap = scanner.scan(projectDirectory: quotedProject)
        #expect(quotedSnap.projectBindings == ["nodejs": "22.0.0", "python": "3.12.8"])

        // Case-insensitive raw TCC check catches lowercase/uppercase variants without symlink resolution.
        for variant in ["desktop/case-proj", "DOCUMENTS/case-repo", "downloads/case-tmp", "library/cloudstorage/z"] {
            let variantURL = root.appendingPathComponent(variant, isDirectory: true)
            #expect(VfoxDiskInventoryScanner.isTCCProtectedPath(variantURL, homeDirectoryURL: paths.homeDirectoryURL))
        }
        // Symlink outside TCC pointing into Desktop is also blocked by resolved fallback.
        let desktopReal = root.appendingPathComponent("Desktop/real-target", isDirectory: true)
        let outsideLink = root.appendingPathComponent("code/link-to-desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopReal, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: outsideLink, withDestinationURL: desktopReal)
        #expect(VfoxDiskInventoryScanner.isTCCProtectedPath(outsideLink, homeDirectoryURL: paths.homeDirectoryURL))
    }

    @Test("Pure-Swift YAML parser ignores symlinked config.yaml and handles single/double quotes")
    func configYAMLParsingAndSymlinkGuard() throws {
        let root = try makeIsolatedRoot(prefix: "yaml")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(
            VfoxDiskInventoryScanner.parseSDKPath(fromConfigYAML: "storage:\n  sdkPath: '/opt/sdks'\n") == "/opt/sdks")
        #expect(
            VfoxDiskInventoryScanner.parseSDKPath(
                fromConfigYAML: "other:\n  sdkPath: /nope\nstorage:\n  sdkPath: \"~/sdks\"\n") == "~/sdks")
        #expect(VfoxDiskInventoryScanner.parseSDKPath(fromConfigYAML: "storage:\nother:\n  sdkPath: /nope\n") == nil)

        let paths = AppPaths.isolated(root: root)
        try FileManager.default.createDirectory(at: paths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("real-config.yaml")
        try Data("storage:\n  sdkPath: /tmp/bad\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: paths.vfoxConfigFileURL, withDestinationURL: target)
        #expect(VfoxDiskInventoryScanner(paths: paths).readConfiguredSDKPath() == nil)
    }

    @Test("VfoxDiskInventoryScanner completes in milliseconds without subprocesses (TSan-aware)")
    func diskScanPerformanceBenchmark() throws {
        let root = try makeIsolatedRoot(prefix: "bench")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let cacheDir = paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true)
        for sdk in ["nodejs", "java", "python", "golang", "rust"] {
            for minor in 0..<4 {
                try FileManager.default.createDirectory(
                    at: cacheDir.appendingPathComponent("\(sdk)/v-1.\(minor).0", isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
        }

        let scanner = VfoxDiskInventoryScanner(paths: paths)
        let clock = ContinuousClock()
        let start = clock.now
        let snapshot = scanner.scan()
        let elapsed = start.duration(to: clock.now)
        let elapsedMS =
            Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        let tsan = Self.isRunningUnderThreadSanitizer()
        let boundMS = tsan ? 80.0 : 25.0
        #expect(snapshot.sdkRecords.count == 20)
        #expect(elapsedMS < boundMS, "vfox disk scan took \(elapsedMS) ms (bound=\(boundMS) ms, tsan=\(tsan))")
    }
}

import Dispatch
import Foundation
import Testing

@testable import RackCore

@Suite("Brew Native Receipt Scanner & Version Comparator")
struct BrewNativeInventoryTests {
    private static func isRunningUnderThreadSanitizer() -> Bool {
        DispatchQueue.global(qos: .userInitiated).sync {
            Thread.callStackSymbols.contains { $0.localizedCaseInsensitiveContains("tsan") }
        }
    }

    private static func fixtureURL(_ relativePath: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(relativePath)
    }

    private func makeIsolatedPaths(prefix: String) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-brew-native-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    @Test("BrewReceiptScanner handles latest numeric ts, .internal.json, .rb fallback, .upgrading, symlinks, and pins")
    func caskroomMetadataAndPins() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "caskroom")
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        try fm.createDirectory(at: paths.homebrewPrefixURL, withIntermediateDirectories: true)
        try fm.copyItem(at: Self.fixtureURL("caskroom_upgrading"), to: paths.homebrewCaskroomURL)

        // Add a symlinked cask directory that MUST be ignored.
        let outsideDir = root.appendingPathComponent("outside-cask", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: paths.homebrewCaskroomURL.appendingPathComponent("evil-link"),
            withDestinationURL: outsideDir
        )

        // Add pinned formula & pinned cask symlinks.
        try fm.createDirectory(at: paths.varHomebrewPinnedDirURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.varHomebrewPinnedCasksDirURL, withIntermediateDirectories: true)
        let jqDir = paths.homebrewCellarURL.appendingPathComponent("jq/1.7.1", isDirectory: true)
        try fm.createDirectory(at: jqDir, withIntermediateDirectories: true)
        try Data(
            """
            {"time":1797000000,"installed_on_request":true,"aliases":[],"runtime_dependencies":[],"source":{"tap":"homebrew/core","versions":{"stable":"1.7.1","version_scheme":0}}}
            """.utf8
        ).write(to: jqDir.appendingPathComponent("INSTALL_RECEIPT.json"))
        try fm.createSymbolicLink(
            at: paths.varHomebrewPinnedDirURL.appendingPathComponent("jq"),
            withDestinationURL: jqDir
        )
        let coteditorVerDir = paths.homebrewCaskroomURL.appendingPathComponent("coteditor/5.1.0", isDirectory: true)
        try fm.createDirectory(at: coteditorVerDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: paths.varHomebrewPinnedCasksDirURL.appendingPathComponent("coteditor"),
            withDestinationURL: coteditorVerDir
        )

        let scanner = BrewReceiptScanner(paths: paths)
        let catalog = [
            BrewCatalogRecord(kind: .formula, token: "jq", version: "1.7.2", hasService: false, kegOnly: false),
            BrewCatalogRecord(kind: .cask, token: "coteditor", version: "5.2.0", autoUpdates: true),
            BrewCatalogRecord(kind: .cask, token: "legacy-rb", version: "2.3.4", autoUpdates: true),
        ]
        let result = scanner.scan(catalogRecords: catalog, greedy: false)

        // chrome.upgrading and evil-link must be skipped.
        #expect(result.skippedDirectories.contains { $0.hasSuffix("chrome.upgrading") })
        #expect(result.skippedDirectories.contains { $0.hasSuffix("evil-link") })
        #expect(!result.inventory.contains { $0.token.contains("chrome") || $0.token == "evil-link" })

        let jq = try #require(result.inventory.first { $0.token == "jq" })
        #expect(jq.pinned == true)
        #expect(jq.pinnedVersion == "1.7.1")
        #expect(jq.outdated == true)

        let coteditor = try #require(result.inventory.first { $0.token == "coteditor" })
        #expect(coteditor.installedVersion == "5.1.0")  // picked latest numeric <ts> .internal.json
        #expect(coteditor.pinned == true)
        #expect(coteditor.pinnedVersion == "5.1.0")
        #expect(coteditor.autoUpdates == true)
        #expect(coteditor.outdated == false)  // auto_updates skipped without greedy
        #expect(
            coteditor.appPaths == [paths.defaultApplicationsDirectoryURL.appendingPathComponent("CotEditor.app").path])

        let legacyRB = try #require(result.inventory.first { $0.token == "legacy-rb" })
        #expect(legacyRB.installedVersion == "2.3.4")
        #expect(legacyRB.autoUpdates == true)
        #expect(
            legacyRB.appPaths == [paths.defaultApplicationsDirectoryURL.appendingPathComponent("LegacyRB.app").path])

        #expect(result.edges.contains { $0.parentID == coteditor.id && $0.depToken == "jq" && $0.depKind == .formula })
        #expect(
            result.edges.contains { $0.parentID == legacyRB.id && $0.depToken == "ripgrep" && $0.depKind == .formula })
    }

    @Test("BrewReceiptScanner normalizes aliases/oldnames and Cask->Formula edges for InstalledGraphRepo")
    func aliasedDepsAndCaskEdgesPreventFalseOrphans() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "aliases")
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        try fm.createDirectory(at: paths.homebrewPrefixURL, withIntermediateDirectories: true)
        try fm.copyItem(at: Self.fixtureURL("receipt_aliased_deps/Cellar"), to: paths.homebrewCellarURL)
        try fm.copyItem(at: Self.fixtureURL("receipt_aliased_deps/Caskroom"), to: paths.homebrewCaskroomURL)

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogRepo = BrewCatalogRepo(databaseManager: dbManager)
        try catalogRepo.replace(
            kind: .formula,
            records: [
                BrewCatalogRecord(
                    kind: .formula,
                    token: "foo",
                    aliasesText: "libfoo",
                    oldnamesText: "legacy-foo",
                    version: "1.0.0"
                ),
                BrewCatalogRecord(kind: .formula, token: "ffmpeg", version: "7.2.0", disabled: true),
                BrewCatalogRecord(kind: .formula, token: "bar", version: "2.0.0"),
            ]
        )

        let scanner = BrewReceiptScanner(paths: paths)
        let result = try scanner.scanAndPersist(databaseManager: dbManager)
        #expect(result.inventory.count == 4)

        let ffmpeg = try #require(result.inventory.first { $0.token == "ffmpeg" })
        #expect(ffmpeg.outdated == false)  // disabled short-circuits outdated

        let graphRepo = InstalledGraphRepo(databaseManager: dbManager)
        #expect(try graphRepo.leaves().map(\.token) == ["bar"])
        #expect(try graphRepo.leavesInstalledOnRequest().map(\.token) == ["bar"])
        #expect(try graphRepo.orphanedDependencies().isEmpty)
        #expect(try graphRepo.reverseDependents(of: "foo") == ["formula:homebrew/core/bar"])
        #expect(try graphRepo.reverseDependents(of: "ffmpeg") == ["cask:homebrew/cask/video-app"])
    }

    @Test("BrewVersionComparator handles disabled, version_scheme, revision, HEAD, pre-release, and auto_updates plist")
    func versionComparatorSemantics() throws {
        let (root, _) = try makeIsolatedPaths(prefix: "plist")
        defer { try? FileManager.default.removeItem(at: root) }

        // disabled == true short-circuits outdated
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.0.0",
                catalogVersion: "9.9.9",
                disabled: true
            ) == false
        )
        // Ascending version_scheme bump marks outdated on any mismatch
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "20260101",
                installedVersionScheme: 0,
                catalogVersion: "1.0.0",
                catalogVersionScheme: 1
            ) == true
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.0.0",
                installedVersionScheme: 1,
                catalogVersion: "2.0.0",
                catalogVersionScheme: 0
            ) == false
        )
        // revision tie-break
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3",
                catalogVersion: "1.2.3",
                catalogRevision: 1
            ) == true
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3_2",
                catalogVersion: "1.2.3",
                catalogRevision: 2
            ) == false
        )
        // HEAD skipped unless forced
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "HEAD-abc123",
                catalogVersion: "2.0.0"
            ) == false
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "HEAD-abc123",
                catalogVersion: "HEAD-def456",
                forceHEAD: true
            ) == true
        )
        // Base version ordering
        #expect(BrewVersionComparator.compareBaseVersions("1.2.0", "1.10.0") == .orderedAscending)
        #expect(BrewVersionComparator.compareBaseVersions("2.0-rc1", "2.0") == .orderedAscending)
        #expect(BrewVersionComparator.compareBaseVersions("2.0", "2.0p1") == .orderedAscending)
        #expect(BrewVersionComparator.compareBaseVersions("2.0.0", "2.0") == .orderedSame)

        // auto_updates Info.plist read via PropertyListDecoder (XML + binary fallback + symlink rejected)
        let appURL = root.appendingPathComponent("Sample.app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        let plistData = try PropertyListEncoder().encode(["CFBundleShortVersionString": "4.2.0"])
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "4.0.0",
                catalogVersion: "4.3.0",
                autoUpdates: true,
                greedy: false,
                appPaths: [appURL.path]
            ) == false
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "4.0.0",
                catalogVersion: "4.3.0",
                autoUpdates: true,
                greedy: true,
                appPaths: [appURL.path]
            ) == true
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "4.0.0",
                catalogVersion: "4.2.0",
                autoUpdates: true,
                greedy: true,
                appPaths: [appURL.path]
            ) == false
        )

        // Fallback to CFBundleVersion when short version absent; symlink Info.plist returns nil.
        let fallbackApp = root.appendingPathComponent("Fallback.app", isDirectory: true)
        let fbContents = fallbackApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: fbContents, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(["CFBundleVersion": "900"]).write(to: fbContents.appendingPathComponent("Info.plist"))
        #expect(BrewVersionComparator.readAppBundleVersion(at: fallbackApp) == "900")

        let symApp = root.appendingPathComponent("Sym.app", isDirectory: true)
        let symContents = symApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: symContents, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symContents.appendingPathComponent("Info.plist"),
            withDestinationURL: contentsURL.appendingPathComponent("Info.plist")
        )
        #expect(BrewVersionComparator.readAppBundleVersion(at: symApp) == nil)
    }

    @Test("150-package native receipt scan & version compare stay fast (TSan-aware)")
    func nativeScanPerformanceBenchmark() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "bench")
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        var catalog: [BrewCatalogRecord] = []
        for idx in 0..<150 {
            let token = "pkg-\(idx)"
            let dir = paths.homebrewCellarURL.appendingPathComponent("\(token)/1.\(idx % 10).0", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(
                """
                {"time":1797000000,"installed_on_request":\(idx % 3 == 0),"aliases":[],"runtime_dependencies":[],"source":{"tap":"homebrew/core","versions":{"stable":"1.\(idx % 10).0","version_scheme":0}}}
                """.utf8
            ).write(to: dir.appendingPathComponent("INSTALL_RECEIPT.json"))
            catalog.append(BrewCatalogRecord(kind: .formula, token: token, version: "1.\((idx % 10) + 1).0"))
        }

        let scanner = BrewReceiptScanner(paths: paths)
        let clock = ContinuousClock()
        let start = clock.now
        let result = scanner.scan(catalogRecords: catalog)
        let elapsed = start.duration(to: clock.now)
        let elapsedMS =
            Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        let tsan = Self.isRunningUnderThreadSanitizer()
        let boundMS = tsan ? 500.0 : 120.0
        #expect(result.inventory.count == 150)
        #expect(elapsedMS < boundMS, "150-package scan took \(elapsedMS) ms (bound=\(boundMS) ms, tsan=\(tsan))")
    }

    @Test("Resolves appdir precedence, target/lastPathComponent, version tie-breaks, and comparator edge cases")
    func receiptAppDirTargetAndComparatorEdgeCases() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "edges")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        // Formula equal-timestamp tie-break chooses 1.10.0 over 1.9.0 and 1.2.3_10 over 1.2.3_2.
        for (token, versions) in [("numver", ["1.9.0", "1.10.0"]), ("revver", ["1.2.3_2", "1.2.3_10"])] {
            for ver in versions {
                let dir = paths.homebrewCellarURL.appendingPathComponent("\(token)/\(ver)", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(
                    #"{"time":1700000000,"installed_on_request":true,"source":{"tap":"homebrew/core"}}"#.utf8
                ).write(to: dir.appendingPathComponent("INSTALL_RECEIPT.json"))
            }
        }

        // Cask config.json precedence (explicit > env > default) + target + nested lastPathComponent.
        let caskMeta = paths.homebrewCaskroomURL.appendingPathComponent("target-app/.metadata", isDirectory: true)
        let tsDir = caskMeta.appendingPathComponent("1.0.0/20261201000000.000/Casks", isDirectory: true)
        try fm.createDirectory(at: tsDir, withIntermediateDirectories: true)
        let explicitApps = root.appendingPathComponent("ExplicitApps", isDirectory: true)
        try Data(
            """
            {"explicit":{"appdir":"\(explicitApps.path)"},"env":{"appdir":"/EnvApps"},"default":{"appdir":"/DefaultApps"}}
            """.utf8
        ).write(to: caskMeta.appendingPathComponent("config.json"))
        try Data(
            """
            {"version":"1.0.0","tap":"homebrew/cask","artifacts":[{"app":["Source.app",{"target":"Renamed.app"}]},{"app":["Nested/Inner.app"]}]}
            """.utf8
        ).write(to: tsDir.appendingPathComponent("target-app.json"))

        // Cask without metadata falls back to BrewVersionComparator max directory version.
        for ver in ["1.9.0", "1.10.0"] {
            try fm.createDirectory(
                at: paths.homebrewCaskroomURL.appendingPathComponent("bare-cask/\(ver)", isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        let envOnlyCfg = try JSONDecoder().decode(
            CaskMetadataConfigDTO.self,
            from: Data(#"{"env":{"appdir":"/EnvApps"},"default":{"appdir":"/DefaultApps"}}"#.utf8)
        )
        #expect(BrewReceiptScanner.resolveAppDir(config: envOnlyCfg, paths: paths).path == "/EnvApps")
        let defaultOnlyCfg = try JSONDecoder().decode(
            CaskMetadataConfigDTO.self,
            from: Data(#"{"default":{"appdir":"/DefaultApps"}}"#.utf8)
        )
        #expect(BrewReceiptScanner.resolveAppDir(config: defaultOnlyCfg, paths: paths).path == "/DefaultApps")

        let result = BrewReceiptScanner(paths: paths).scan()
        #expect(result.inventory.first { $0.token == "numver" }?.installedVersion == "1.10.0")
        #expect(result.inventory.first { $0.token == "revver" }?.installedVersion == "1.2.3_10")
        #expect(result.inventory.first { $0.token == "bare-cask" }?.installedVersion == "1.10.0")
        #expect(
            result.inventory.first { $0.token == "target-app" }?.appPaths
                == [
                    explicitApps.appendingPathComponent("Renamed.app").path,
                    explicitApps.appendingPathComponent("Inner.app").path,
                ]
        )

        // P2-4: trailing-zero continue, digit overflow preserving tokens, and comma-tagged auto_updates && greedy.
        #expect(BrewVersionComparator.compareBaseVersions("1.0", "1.0.0.1") == .orderedAscending)
        #expect(BrewVersionComparator.compareBaseVersions("1.0.0.0", "1.0") == .orderedSame)
        #expect(BrewVersionComparator.compareBaseVersions("1.0", "1.0.0-alpha1") == .orderedDescending)
        #expect(
            BrewVersionComparator.compareBaseVersions(
                "1.99999999999999999999999999.2",
                "1.99999999999999999999999999.3"
            ) == .orderedAscending
        )
        #expect(
            BrewVersionComparator.compareBaseVersions(
                "1.99999999999999999999999999.9",
                "2.99999999999999999999999999.1"
            ) == .orderedAscending
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3,4500", catalogVersion: "1.2.3,4567",
                autoUpdates: true, greedy: true, appPaths: ["/Apps/App.app"],
                appVersionReader: { _ in "1.2.3" }
            ) == false
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3,4500", catalogVersion: "1.2.4,1",
                autoUpdates: true, greedy: true, appPaths: ["/Apps/App.app"],
                appVersionReader: { _ in "1.2.3" }
            ) == true
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3,4500", catalogVersion: "1.2.3,4567", catalogRevision: 1,
                autoUpdates: true, greedy: true, appPaths: ["/Apps/App.app"],
                appVersionReader: { _ in "1.2.3" }
            ) == true
        )
        #expect(
            BrewVersionComparator.isOutdated(
                installedVersion: "1.2.3,4500", catalogVersion: "1.2.3,4567",
                autoUpdates: true, greedy: true, appPaths: ["/Apps/App.app"],
                appVersionReader: { _ in "1.2.3,4500" }
            ) == true
        )
    }
}

import Foundation
import GRDB
import Testing

@testable import RackCore

@Suite("Catalog v3 Schema, 3-Segment PK, FTS5 Triggers & Repos")
struct CatalogV3ReposTests {
    private func makeIsolatedPaths(prefix: String) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-v3-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    @Test("v2 -> v3 catalog.db upgrade rebuilds in-place preserving file inode")
    func v2ToV3InPlaceRebuildPreservesInode() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "upgrade")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)
        var config = Configuration()
        config.label = "LegacyV2"
        let legacyPool = try DatabasePool(path: paths.catalogDBURL.path, configuration: config)
        try legacyPool.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE brew_catalog (id TEXT PRIMARY KEY, token TEXT);
                    INSERT INTO brew_catalog (id, token) VALUES ('formula:jq', 'jq');
                    PRAGMA user_version = 2;
                    """
            )
        }
        try legacyPool.close()

        let inodeBefore = try #require(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode)

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let inodeAfter = try #require(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode)
        #expect(inodeAfter == inodeBefore)

        let version = try manager.readCatalog { db in
            try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == 3)
        #expect(DatabaseManager.currentCatalogSchemaVersion == 3)

        let tableNames = Set(
            try manager.readCatalog { db in
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('table', 'trigger')")
            } ?? []
        )
        for required in [
            "brew_catalog", "brew_catalog_fts", "brew_catalog_ai", "brew_catalog_ad", "brew_catalog_au",
            "brew_catalog_detail", "installed_inventory", "installed_deps_edges",
            "brew_advisories", "brew_executables", "osv_advisories_cache",
            "vfox_installed_sdks", "environment_snapshot",
            "vfox_plugins_catalog", "vfox_versions_cache", "diagnostics_cache", "sync_state",
        ] {
            #expect(tableNames.contains(required), "Missing \(required) in v3 catalog.db")
        }
    }

    @Test("3-segment canonical PK isolates same-token third-party taps and avoids double tap prefix")
    func canonicalPKNoCollision() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "pk")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(
            BrewPackageID.canonical(kind: .formula, token: "custom/tap/wget", tap: "custom/tap")
                == "formula:custom/tap/wget"
        )
        #expect(
            BrewPackageID.canonical(kind: .formula, token: "custom/tap/wget")
                == "formula:custom/tap/wget"
        )
        #expect(BrewPackageID.canonical(kind: .cask, token: "Zed") == "cask:homebrew/cask/zed")

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        let coreWget = BrewCatalogRecord(
            kind: .formula,
            token: "wget",
            fullName: "wget",
            desc: "Official GNU wget",
            version: "1.25.0",
            versionScheme: 1,
            revision: 2,
            tap: "homebrew/core",
            hasService: true,
            kegOnly: true
        )
        let tapWget = BrewCatalogRecord(
            kind: .formula,
            token: "wget",
            fullName: "custom/tap/wget",
            desc: "Custom tap wget build",
            version: "2.0.0",
            tap: "Custom/Tap"
        )
        #expect(coreWget.id == "formula:homebrew/core/wget")
        #expect(tapWget.id == "formula:custom/tap/wget")

        try store.replaceBrewCatalog(kind: .formula, records: [coreWget, tapWget])
        #expect(try store.catalogCount(kind: .formula) == 2)

        let foundCore = try #require(try store.catalogRecord(kind: .formula, token: "wget", tap: "homebrew/core"))
        let foundTap = try #require(try store.catalogRecord(kind: .formula, token: "wget", tap: "custom/tap"))
        #expect(foundCore.version == "1.25.0")
        #expect(foundCore.versionScheme == 1)
        #expect(foundCore.revision == 2)
        #expect(foundCore.hasService == true)
        #expect(foundCore.kegOnly == true)
        #expect(foundTap.version == "2.0.0")

        let defaultLookup = try #require(try store.catalogRecord(kind: .formula, token: "wget"))
        #expect(defaultLookup.id == "formula:homebrew/core/wget")
    }

    @Test("FTS5 external-content triggers stay consistent across incremental INSERT, UPDATE, and DELETE")
    func fts5IncrementalTriggersAndIntegrityCheck() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "fts-triggers")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        let v1 = BrewCatalogRecord(
            kind: .formula,
            token: "alpha-cli",
            displayName: "Alpha CLI",
            desc: "uniquezebra initial descriptor",
            version: "1.0.0"
        )
        try store.brewCatalog.upsert(v1)
        #expect(try store.search(query: "uniquezebra").map(\.id) == ["formula:homebrew/core/alpha-cli"])

        // Incremental UPDATE must delete old FTS tokens and index new ones.
        let v2 = BrewCatalogRecord(
            kind: .formula,
            token: "alpha-cli",
            displayName: "Alpha CLI",
            desc: "brightgiraffe updated descriptor",
            version: "2.0.0"
        )
        try store.brewCatalog.upsert(v2)
        #expect(try store.search(query: "uniquezebra").isEmpty)
        #expect(try store.search(query: "brightgiraffe").map(\.id) == ["formula:homebrew/core/alpha-cli"])

        // Incremental DELETE must purge FTS index entry cleanly.
        try store.brewCatalog.delete(id: v2.id)
        #expect(try store.search(query: "brightgiraffe").isEmpty)

        // Verify SQLite FTS5 internal integrity check and full DB PRAGMA integrity_check.
        try manager.writeCatalog { db in
            try db.execute(sql: "INSERT INTO brew_catalog_fts(brew_catalog_fts) VALUES('integrity-check')")
        }
        let dbIntegrity: String? =
            try manager.readCatalog { db in
                try String.fetchOne(db, sql: "PRAGMA integrity_check")
            } ?? nil
        #expect(dbIntegrity?.lowercased() == "ok")
    }

    @Test("All 7 new v3 catalog tables, InstalledGraphRepo leaves queries, and VfoxProvenanceRepo work")
    func v3ReposAndGraphQueries() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "repos")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let catalog = CatalogStore(databaseManager: manager)
        let state = StateStore(databaseManager: manager)
        let now = Date(timeIntervalSince1970: 1_797_100_000)

        // 1. brew_catalog_detail & brew_executables
        let detail = BrewCatalogDetailRecord(
            id: "formula:homebrew/core/ripgrep",
            homepage: "https://github.com/BurntSushi/ripgrep",
            license: "MIT",
            dependenciesJSON: #"["pcre2"]"#,
            tapGitHead: "abc123",
            rubySourcePath: "Formula/r/ripgrep.rb",
            rubySourceSHA256: "deadbeef"
        )
        try catalog.brewCatalog.upsertDetails([detail])
        #expect(try catalog.brewCatalog.detail(forID: detail.id) == detail)

        try catalog.brewCatalog.replaceExecutables([BrewExecutableRecord(executable: "rg", formulaToken: "ripgrep")])
        #expect(try catalog.brewCatalog.formulaeProviding(executable: "rg") == ["ripgrep"])

        // 2. brew_advisories
        let adv = BrewAdvisoryRecord(formulaName: "openssl@3", vulnID: "BREW-2026-0001", payloadJSON: "{}")
        try catalog.brewAdvisories.replaceAll([adv])
        try catalog.brewAdvisories.upsert(
            BrewAdvisoryRecord(formulaName: "openssl@3", vulnID: "BREW-2026-0002", payloadJSON: "{}")
        )
        #expect(try catalog.brewAdvisories.count() == 2)
        #expect(try catalog.brewAdvisories.advisories(forFormula: "openssl@3").count == 2)

        // 3. osv_advisories_cache
        let osv = OSVCacheRecord(
            vulnID: "GHSA-xxxx", modified: "2026-12-01T00:00:00Z", payloadJSON: "{}", fetchedAt: now)
        try catalog.osvCache.upsert(osv)
        #expect(try catalog.osvCache.record(forVulnID: "GHSA-xxxx") == osv)
        try catalog.osvCache.delete(vulnID: "GHSA-xxxx")
        #expect(try catalog.osvCache.record(forVulnID: "GHSA-xxxx") == nil)

        // 4. vfox_installed_sdks
        let sdk = VfoxInstalledSDKRecord(sdk: "nodejs", version: "22.14.0", alias: "lts", scope: "global", path: "/p")
        try catalog.vfoxSnapshots.replaceInstalledSDKs([sdk])
        #expect(try catalog.vfoxSnapshots.listInstalledSDKs(sdk: "nodejs") == [sdk])
        #expect(try catalog.vfoxSnapshots.listInstalledSDKs() == [sdk])

        // 5. environment_snapshot
        let snap = EnvironmentSnapshotRecord(key: "zsh", fingerprint: "fp1", payloadJSON: "{}", updatedAt: now)
        try catalog.envSnapshots.upsertSnapshot(snap)
        #expect(try catalog.envSnapshots.snapshot(forKey: "zsh") == snap)
        try catalog.envSnapshots.deleteSnapshot(forKey: "zsh")
        #expect(try catalog.envSnapshots.snapshot(forKey: "zsh") == nil)

        // 6. installed_deps_edges + leaves / leaves -r / leaves -p / reverse dependents
        try catalog.installedGraph.replaceInventory([
            InstalledInventoryRecord(
                kind: .formula, token: "ripgrep", tap: "homebrew/core",
                installedVersion: "14.1.1", installedOnRequest: true, updatedAt: now
            ),
            InstalledInventoryRecord(
                kind: .formula, token: "pcre2", tap: "homebrew/core",
                installedVersion: "10.44", installedOnRequest: false, updatedAt: now
            ),
            InstalledInventoryRecord(
                kind: .formula, token: "orphan-lib", tap: "homebrew/core",
                installedVersion: "1.0.0", installedOnRequest: false, updatedAt: now
            ),
        ])
        try catalog.installedGraph.replaceEdges([
            InstalledDepEdge(parentID: "formula:homebrew/core/ripgrep", depToken: "pcre2", depKind: .formula)
        ])
        #expect(try catalog.installedGraph.listEdges().count == 1)
        #expect(try catalog.installedGraph.reverseDependents(of: "pcre2") == ["formula:homebrew/core/ripgrep"])
        #expect(try catalog.installedGraph.leaves().map(\.token) == ["orphan-lib", "ripgrep"])
        #expect(try catalog.installedGraph.leavesInstalledOnRequest().map(\.token) == ["ripgrep"])
        #expect(try catalog.installedGraph.orphanedDependencies().map(\.token) == ["orphan-lib"])

        // 7. VfoxProvenanceRepo (case-insensitive COLLATE NOCASE + vfox_pending_global)
        let prov = VfoxPluginProvenanceRecord(
            pluginName: "NodeJS",
            sourceKind: .official,
            trustedTreeSHA256: "abcdef",
            verifiedAt: now
        )
        try state.vfoxProvenance.upsert(prov)
        #expect(try state.vfoxProvenance.record(for: "nodejs")?.trustedTreeSHA256 == "abcdef")
        #expect(try state.vfoxProvenance.allRecords().count == 1)
        try state.vfoxProvenance.delete(pluginName: "NODEJS")
        #expect(try state.vfoxProvenance.record(for: "nodejs") == nil)

        let pending = VfoxPendingGlobalRecord(pluginName: "Python", version: "3.13.2", updatedAt: now)
        try state.vfoxProvenance.setPendingGlobal(pending)
        #expect(try state.vfoxProvenance.pendingGlobal(for: "python")?.version == "3.13.2")
        #expect(try state.vfoxProvenance.allPendingGlobals().count == 1)
        try state.vfoxProvenance.clearPendingGlobal(for: "PYTHON")
        #expect(try state.vfoxProvenance.allPendingGlobals().isEmpty)

        // 8. SyncSource new enum cases round-trip.
        let pkgSync = SyncStateRecord(source: .brewPackages, recordCount: 10)
        let advSync = SyncStateRecord(source: .brewAdvisories, recordCount: 3)
        try catalog.upsertSyncState(pkgSync)
        try catalog.upsertSyncState(advSync)
        #expect(try catalog.syncState(for: .brewPackages) == pkgSync)
        #expect(try catalog.syncState(for: .brewAdvisories) == advSync)
    }

    @Test("Batch B: .all search includes 3P tap, staging count dedups, and graph edges are tap-qualified")
    func batchBCatalogAndGraphFixes() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "batchb")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let catalog = CatalogStore(databaseManager: manager)
        let now = Date(timeIntervalSince1970: 1_797_100_000)

        // 1. replaceInBatches returns staging COUNT(*) after INSERT OR REPLACE deduplication.
        let r1 = BrewCatalogRecord(kind: .formula, token: "dup-pkg", version: "1.0.0", tap: "homebrew/core")
        let r2 = BrewCatalogRecord(kind: .formula, token: "dup-pkg", version: "1.1.0", tap: "homebrew/core")
        let stagedCount = try catalog.brewCatalog.replaceInBatches(kind: .formula) { consume in
            try consume([r1, r2])
        }
        #expect(stagedCount == 1)
        #expect(try catalog.brewCatalog.count(kind: .formula) == 1)

        // 2. Installed third-party tap missing from brew_catalog still appears in statusFilter == .all search.
        let thirdParty = InstalledInventoryRecord(
            kind: .formula, token: "customtool", tap: "acme/tools", installedVersion: "0.9.0", updatedAt: now
        )
        let coreApp = InstalledInventoryRecord(
            kind: .formula, token: "app", tap: "homebrew/core", installedVersion: "1.0.0", updatedAt: now
        )
        try catalog.installedGraph.replaceInventoryAndEdges(
            [thirdParty, coreApp],
            edges: [
                InstalledDepEdge(parentID: coreApp.id, depToken: "acme/tools/customtool", depKind: .formula),
                InstalledDepEdge(
                    parentID: "formula:homebrew/core/ghost",
                    depToken: "acme/tools/customtool",
                    depKind: .formula
                ),
            ]
        )
        let allMatches = try catalog.brewCatalog.search(query: "customtool", statusFilter: .all)
        #expect(allMatches.contains { $0.record.token == "customtool" && $0.record.tap == "acme/tools" })

        // 3. reverseDependents ignores uninstalled orphan parent edges and distinguishes taps.
        let acmeDeps = try catalog.installedGraph.reverseDependents(of: "customtool", tap: "acme/tools")
        #expect(acmeDeps == [coreApp.id])
        let otherTapDeps = try catalog.installedGraph.reverseDependents(of: "customtool", tap: "other/tap")
        #expect(otherTapDeps.isEmpty)
    }
}

import Dispatch
import Foundation
import GRDB
import Testing

@testable import RackCore

@Suite("Dual SQLite WAL Storage, StateStore, PlanStore, and CatalogStore")
struct CatalogAndStateDBTests {
    private static func isRunningUnderThreadSanitizer() -> Bool {
        DispatchQueue.global(qos: .userInitiated).sync {
            Thread.callStackSymbols.contains { $0.localizedCaseInsensitiveContains("tsan") }
        }
    }

    private func makeIsolatedPaths(prefix: String) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-db-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    // MARK: - DatabaseManager Initialization, WAL Persistence & Lifecycle

    @Test("DatabaseManager initializes dual WAL DBs, enforces 0o700 dirs, persists WAL, and closes cleanly")
    func dualDBInitWALAndClose() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "wal-init")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        #expect(manager.isReadOnly == false)
        #expect(manager.isStateReady == true)
        #expect(manager.isCatalogReady == true)

        let appSupportStat = UnsafeDarwinBridge.inspectPath(paths.appSupportDirURL.path)
        let cachesStat = UnsafeDarwinBridge.inspectPath(paths.cachesDirURL.path)
        #expect(appSupportStat.permissions == 0o700)
        #expect(cachesStat.permissions == 0o700)

        let stateJournalMode = try manager.readState { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        let catalogJournalMode = try manager.readCatalog { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        let stateSynchronous = try manager.writeState { db in
            try Int.fetchOne(db, sql: "PRAGMA synchronous") ?? -1
        }
        let catalogSynchronous = try manager.writeCatalog { db in
            try Int.fetchOne(db, sql: "PRAGMA synchronous") ?? -1
        }
        let catalogUserVersion = try manager.readCatalog { db in
            try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(stateJournalMode?.lowercased() == "wal")
        #expect(catalogJournalMode?.lowercased() == "wal")
        #expect(stateSynchronous == 2)  // FULL for durable state.db
        #expect(catalogSynchronous == 1)  // NORMAL for rebuildable catalog.db
        #expect(catalogUserVersion == DatabaseManager.currentCatalogSchemaVersion)

        let stateStore = StateStore(databaseManager: manager)
        try stateStore.setUIViewMode(.advanced)
        let catalogStore = CatalogStore(databaseManager: manager)
        try catalogStore.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "jq", desc: "Lightweight JSON processor")]
        )

        try manager.closeAll()
        #expect(manager.isStateReady == false)
        #expect(manager.isCatalogReady == false)

        // Closing again is a safe no-op.
        try manager.closeAll()

        // SQLITE_FCNTL_PERSIST_WAL ensures -wal files survive pool closure for read-only CLI/MCP clients.
        #expect(FileManager.default.fileExists(atPath: paths.stateDBURL.path + "-wal") == true)
        #expect(FileManager.default.fileExists(atPath: paths.catalogDBURL.path + "-wal") == true)

        // Accessing a closed read-write manager throws RackError.databaseError.
        #expect(throws: RackError.self) {
            _ = try stateStore.uiViewMode()
        }
        #expect(throws: RackError.self) {
            try stateStore.setUIViewMode(.recommended)
        }
        #expect(throws: RackError.self) {
            _ = try catalogStore.catalogCount()
        }
        #expect(throws: RackError.self) {
            try catalogStore.replaceBrewCatalog(kind: .formula, records: [])
        }
        #expect(throws: RackError.self) {
            try manager.rebuildCatalogSchemaInPlace()
        }
    }

    @Test("DatabaseManager rejects symlinked storage directories")
    func rejectsSymlinkedStorageDirectories() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "symlink-dir")
        defer { try? FileManager.default.removeItem(at: root) }

        let realDir = root.appendingPathComponent("real-target", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: paths.appSupportDirURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: paths.appSupportDirURL, withDestinationURL: realDir)

        do {
            _ = try DatabaseManager(paths: paths, readonly: false)
            Issue.record("Expected configSymlinkDetected error when appSupportDirURL is a symlink.")
        } catch .configSymlinkDetected {
            // Expected.
        } catch {
            Issue.record("Unexpected RackError: \(error)")
        }
    }

    @Test("rebuildCatalogSchemaInPlace and PRAGMA user_version upgrade preserve catalog.db inode")
    func catalogSchemaRebuildPreservesInode() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "inode-stable")
        defer { try? FileManager.default.removeItem(at: root) }

        let writerManager = try DatabaseManager(paths: paths, readonly: false)
        let catalogStore = CatalogStore(databaseManager: writerManager)
        try catalogStore.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "ripgrep", desc: "Fast grep")]
        )

        let initialStat = UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path)
        let initialInode = try #require(initialStat.inode)

        // Open a concurrent read-only client before rebuilding.
        let readOnlyManager = try DatabaseManager(paths: paths, readonly: true)
        let readOnlyCatalog = CatalogStore(databaseManager: readOnlyManager)
        #expect(try readOnlyCatalog.catalogCount() == 1)
        #expect(throws: RackError.self) {
            try readOnlyManager.rebuildCatalogSchemaInPlace()
        }

        // 1. Explicit in-place schema rebuild preserves inode.
        try writerManager.rebuildCatalogSchemaInPlace()
        let afterRebuildInode = try #require(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode)
        #expect(afterRebuildInode == initialInode)
        #expect(try readOnlyCatalog.catalogCount() == 0)

        // Re-populate and simulate a schema version mismatch (PRAGMA user_version = 99).
        try catalogStore.replaceBrewCatalog(
            kind: .cask,
            records: [BrewCatalogRecord(kind: .cask, token: "coteditor", desc: "Plain-text editor")]
        )
        try writerManager.writeCatalog { db in
            try db.execute(sql: "PRAGMA user_version = 99")
        }
        try writerManager.closeAll()

        // Read-only client opening a mismatched catalog.db degrades cleanly with isCatalogReady == false.
        let mismatchedReadOnly = try DatabaseManager(paths: paths, readonly: true)
        #expect(!mismatchedReadOnly.isCatalogReady)
        try mismatchedReadOnly.closeAll()

        // 2. Re-opening triggers automatic in-transaction rebuild when user_version != currentCatalogSchemaVersion.
        let upgradedManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? upgradedManager.closeAll() }

        let afterUpgradeInode = try #require(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode)
        #expect(afterUpgradeInode == initialInode)

        let upgradedVersion = try upgradedManager.readCatalog { db in
            try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(upgradedVersion == DatabaseManager.currentCatalogSchemaVersion)

        let upgradedCatalog = CatalogStore(databaseManager: upgradedManager)
        try upgradedCatalog.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "fd", desc: "Fast find")]
        )

        // Existing read-only client still sees live updates on the same inode (no zombie inode).
        let readOnlyResults = try readOnlyCatalog.search(query: "fd")
        #expect(readOnlyResults.map(\.record.token) == ["fd"])

        try readOnlyManager.closeAll()
    }

    @Test("catalog.db unlinks and recovers only on genuine SQLITE_NOTADB or SQLITE_CORRUPT")
    func catalogCorruptionRecovery() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "corrupt")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)

        // Case 1: Garbage non-database file -> SQLITE_NOTADB recovery.
        try Data("not a valid sqlite database header at all".utf8).write(to: paths.catalogDBURL)
        let recovered1 = try DatabaseManager(paths: paths, readonly: false)
        let store1 = CatalogStore(databaseManager: recovered1)
        try store1.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "bat", desc: "Cat clone with wings")]
        )
        #expect(try store1.search(query: "bat").first?.record.token == "bat")
        try recovered1.closeAll()

        // Case 2: Re-open healthy DB, verify quick_check succeeds with same inode.
        let healthyInode = try #require(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode)
        let reopenedHealthy = try DatabaseManager(paths: paths, readonly: false)
        #expect(UnsafeDarwinBridge.inspectPath(paths.catalogDBURL.path).inode == healthyInode)

        // Seed sufficient rows and checkpoint WAL so brew_catalog occupies a non-header root page on disk.
        let seededStore = CatalogStore(databaseManager: reopenedHealthy)
        let seededRecords = (0..<50).map { index in
            BrewCatalogRecord(
                kind: .formula,
                token: "seed-pkg-\(index)",
                desc: "Deterministic catalog fixture record \(index) for page corruption recovery"
            )
        }
        try seededStore.replaceBrewCatalog(kind: .formula, records: seededRecords)
        let pageSize =
            try reopenedHealthy.readCatalog { db in
                try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 0
            } ?? 0
        let rootPage =
            try reopenedHealthy.readCatalog { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT rootpage FROM sqlite_master WHERE type = 'table' AND name = 'brew_catalog'"
                ) ?? 0
            } ?? 0
        try reopenedHealthy.catalogPool?.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try reopenedHealthy.closeAll()

        // Case 3: Deterministically corrupt brew_catalog's root B-tree page while keeping header page 1 intact.
        #expect(pageSize > 0)
        #expect(rootPage > 1)
        let corruptOffset = (rootPage - 1) * pageSize
        var bytes = try Data(contentsOf: paths.catalogDBURL)
        #expect(bytes.count >= corruptOffset + pageSize)
        for offset in corruptOffset..<(corruptOffset + pageSize) {
            bytes[offset] = 0xFF
        }
        try bytes.write(to: paths.catalogDBURL)
        try? FileManager.default.removeItem(atPath: paths.catalogDBURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: paths.catalogDBURL.path + "-shm")

        // Prove the corrupted file still reports user_version == 1 and fails PRAGMA quick_check(1).
        do {
            let probeQueue = try DatabaseQueue(path: paths.catalogDBURL.path)
            let probeResult = try probeQueue.read { db -> (Int32, Bool) in
                let version = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                do {
                    let check = try String.fetchOne(db, sql: "PRAGMA quick_check(1)")
                    return (version, check?.lowercased() != "ok")
                } catch {
                    return (version, true)
                }
            }
            #expect(probeResult.0 == DatabaseManager.currentCatalogSchemaVersion)
            #expect(probeResult.1 == true)
            try probeQueue.close()
        }

        let recovered2 = try DatabaseManager(paths: paths, readonly: false)
        defer { try? recovered2.closeAll() }
        let store2 = CatalogStore(databaseManager: recovered2)
        try store2.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "eza", desc: "Modern ls")]
        )
        #expect(try store2.search(query: "eza").first?.record.token == "eza")
    }

    @Test("Read-only cold-start degrades gracefully with nil pools and creates zero files")
    func readOnlyColdStartGracefulDegradation() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "ro-cold")
        defer { try? FileManager.default.removeItem(at: root) }

        let roManager = try DatabaseManager(paths: paths, readonly: true)
        defer { try? roManager.closeAll() }

        #expect(roManager.isReadOnly == true)
        #expect(roManager.isStateReady == false)
        #expect(roManager.isCatalogReady == false)

        // Must never create directories or DB files on disk in read-only mode.
        #expect(FileManager.default.fileExists(atPath: paths.appSupportDirURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: paths.cachesDirURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateDBURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: paths.catalogDBURL.path) == false)

        let stateStore = StateStore(databaseManager: roManager)
        #expect(try stateStore.uiViewMode() == .recommended)
        #expect(try stateStore.proxyMode() == .disabled)
        #expect(try stateStore.isOnboardingCompleted() == false)
        #expect(try stateStore.isQuickLaunchEnabled() == true)
        #expect(try stateStore.quickLaunchDefaultHotkeyHint() == StateStore.defaultQuickLaunchHotkeyHint)
        #expect(try stateStore.brewCatalogCooldownSeconds() == StateStore.defaultBrewCatalogCooldownSeconds)
        #expect(try stateStore.listLaunchAliases().isEmpty)
        #expect(try stateStore.launchAlias(named: "ce") == nil)
        #expect(try stateStore.launchAliases(forCaskToken: "coteditor").isEmpty)
        #expect(try stateStore.listShellEntries().isEmpty)
        #expect(try stateStore.listRecentProjects().isEmpty)

        let catalogStore = CatalogStore(databaseManager: roManager)
        #expect(try catalogStore.search(query: "jq").isEmpty)
        #expect(try catalogStore.catalogRecord(kind: .formula, token: "jq") == nil)
        #expect(try catalogStore.catalogCount() == 0)
        #expect(try catalogStore.listInstalledInventory().isEmpty)
        #expect(try catalogStore.installedRecord(kind: .formula, token: "jq") == nil)
        #expect(try catalogStore.listVfoxPlugins().isEmpty)
        #expect(try catalogStore.vfoxPlugin(named: "nodejs") == nil)
        #expect(try catalogStore.vfoxVersionsCache(forKey: "k") == nil)
        #expect(try catalogStore.diagnosticSnapshot(for: .brewDoctor) == nil)
        #expect(try catalogStore.listDiagnosticSnapshots().isEmpty)
        #expect(try catalogStore.syncState(for: .brewFormula) == nil)
        #expect(try catalogStore.listSyncStates().isEmpty)

        // Writes in read-only mode fail cleanly with RackError.databaseError.
        #expect(throws: RackError.self) {
            try stateStore.setUIViewMode(.advanced)
        }
        #expect(throws: RackError.self) {
            try catalogStore.replaceBrewCatalog(kind: .formula, records: [])
        }
    }

    // MARK: - StateStore CRUD Tests

    @Test("StateStore persists all 6 preferences, launch aliases, shell entries, and recent projects LRU")
    func stateStoreFullCRUD() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "state-crud")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = StateStore(databaseManager: manager)

        // 1. All 6 locked preferences.
        #expect(AppPreferenceKey.allCases.count == 6)
        try store.setUIViewMode(.advanced)
        try store.setProxyMode(.manual)
        try store.setOnboardingCompleted(true)
        try store.setQuickLaunchEnabled(false)
        try store.setQuickLaunchDefaultHotkeyHint("⌃Space")
        try store.setBrewCatalogCooldownSeconds(43_200)

        #expect(try store.uiViewMode() == .advanced)
        #expect(try store.proxyMode() == .manual)
        #expect(try store.isOnboardingCompleted() == true)
        #expect(try store.isQuickLaunchEnabled() == false)
        #expect(try store.quickLaunchDefaultHotkeyHint() == "⌃Space")
        #expect(try store.brewCatalogCooldownSeconds() == 43_200)

        try store.removePreference(for: .uiViewMode)
        #expect(try store.uiViewMode() == .recommended)

        // Verify corrupt preference JSON throws jsonDecodeFailed.
        try manager.writeState { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO app_preferences (key, value_json, updated_at) VALUES (?, ?, ?)",
                arguments: [AppPreferenceKey.brewCatalogCooldownSeconds.rawValue, "\"not-an-int\"", 0.0]
            )
        }
        #expect(throws: RackError.self) {
            _ = try store.brewCatalogCooldownSeconds()
        }

        // 2. Launch aliases: preserve manual entries while replacing autoCask.
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let manualAlias = LaunchAlias(
            id: "manual-1",
            alias: "ed",
            targetPath: "/Applications/Easydict.app",
            bundleID: "com.izual.Easydict",
            caskToken: nil,
            origin: .manual,
            enabled: true,
            syncTerminalFunc: true,
            createdAt: t0,
            updatedAt: t0
        )
        let autoAlias1 = LaunchAlias(
            id: "auto-1",
            alias: "ce",
            targetPath: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            caskToken: "coteditor",
            origin: .autoCask,
            enabled: true,
            syncTerminalFunc: true,
            createdAt: t0,
            updatedAt: t0
        )
        let autoAliasDisabled = LaunchAlias(
            id: "auto-2",
            alias: "kk",
            targetPath: "/Applications/Keka.app",
            bundleID: "com.aone.keka",
            caskToken: "keka",
            origin: .autoCask,
            enabled: false,
            syncTerminalFunc: false,
            createdAt: t0,
            updatedAt: t0
        )

        try store.upsertLaunchAlias(manualAlias)
        try store.upsertLaunchAlias(autoAlias1)
        try store.upsertLaunchAlias(autoAliasDisabled)

        #expect(try store.launchAlias(named: "ce") == autoAlias1)
        #expect(try store.launchAlias(named: "missing") == nil)
        #expect(try store.launchAliases(forCaskToken: "coteditor") == [autoAlias1])
        #expect(try store.listLaunchAliases().map(\.alias) == ["ce", "ed", "kk"])
        #expect(try store.listLaunchAliases(origin: .autoCask).map(\.alias) == ["ce", "kk"])
        #expect(try store.listLaunchAliases(enabledOnly: true).map(\.alias) == ["ce", "ed"])

        // Reject manual entry passed to replaceAutoCaskAliases.
        #expect(throws: RackError.self) {
            try store.replaceAutoCaskAliases([manualAlias])
        }

        // Replace autoCask entries; manual entry must remain untouched.
        let autoAliasReplacement = LaunchAlias(
            id: "auto-3",
            alias: "cot",
            targetPath: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            caskToken: "coteditor",
            origin: .autoCask,
            enabled: true,
            syncTerminalFunc: true,
            createdAt: t0,
            updatedAt: t0
        )
        try store.replaceAutoCaskAliases([autoAliasReplacement])
        #expect(try store.listLaunchAliases().map(\.alias) == ["cot", "ed"])
        #expect(try store.listLaunchAliases(origin: .manual) == [manualAlias])

        try store.deleteAutoCaskAliases(forCaskToken: "coteditor")
        #expect(try store.listLaunchAliases().map(\.alias) == ["ed"])

        try store.deleteLaunchAlias(id: manualAlias.id)
        #expect(try store.listLaunchAliases().isEmpty)

        // 3. Shell entries CRUD and sort ordering.
        let envEntry = ShellEntry(id: "sh-1", kind: .env, name: "APP_ENV", value: "dev", sortOrder: 2)
        let aliasEntry = ShellEntry(id: "sh-2", kind: .alias, name: "ll", value: "eza -la", sortOrder: 0)
        let presetEntry = ShellEntry(
            id: "sh-3",
            kind: .presetInit,
            name: "starship",
            value: "eval \"$(starship init zsh)\"",
            presetID: "starship",
            enabled: false,
            sortOrder: 1
        )
        try store.upsertShellEntry(envEntry)
        try store.upsertShellEntry(aliasEntry)
        try store.upsertShellEntry(presetEntry)

        #expect(try store.listShellEntries().map(\.id) == ["sh-2", "sh-3", "sh-1"])
        #expect(try store.listShellEntries(kind: .env) == [envEntry])
        #expect(try store.listShellEntries(enabledOnly: true).map(\.id) == ["sh-2", "sh-1"])

        try store.updateShellEntryOrder(["sh-1", "sh-3", "sh-2"])
        #expect(try store.listShellEntries().map(\.id) == ["sh-1", "sh-3", "sh-2"])

        try store.deleteShellEntry(id: "sh-3")
        #expect(try store.listShellEntries().map(\.id) == ["sh-1", "sh-2"])

        // 4. Recent projects LRU upsert & pruning.
        #expect(throws: RackError.self) {
            try store.recordRecentProject(path: "   ")
        }
        try store.recordRecentProject(path: "/tmp/proj-a", openedAt: t0, maxCount: 2)
        try store.recordRecentProject(path: "/tmp/proj-b", openedAt: t0.addingTimeInterval(10), maxCount: 2)
        try store.recordRecentProject(path: "/tmp/proj-c", openedAt: t0.addingTimeInterval(20), maxCount: 2)
        // Re-opening proj-b promotes it above proj-c; proj-a was evicted by maxCount = 2.
        try store.recordRecentProject(path: "/tmp/proj-b", openedAt: t0.addingTimeInterval(30), maxCount: 2)

        #expect(try store.listRecentProjects().map(\.path) == ["/tmp/proj-b", "/tmp/proj-c"])
        #expect(try store.listRecentProjects(limit: 0).isEmpty)

        try store.removeRecentProject(path: "/tmp/proj-b")
        #expect(try store.listRecentProjects().map(\.path) == ["/tmp/proj-c"])
    }

    // MARK: - PlanStore Security, Anti-Replay, TTL & 50-File Quota Tests

    @Test("PlanStore enforces traversal rejection, symlink rejection, UID check, anti-replay, TTL, and 50-file LRU")
    func planStoreSecurityAndLifecycle() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "plan-store")
        defer { try? FileManager.default.removeItem(at: root) }

        let planStore = PlanStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_797_000_000)

        // 1. Save validation rejects empty operations, wrong schema version, and bad targets.
        let emptyPlan = ActionPlan(createdAt: now, source: .cli, operations: [])
        #expect(throws: RackError.self) {
            try planStore.save(emptyPlan, now: now)
        }
        let badSchemaPlan = ActionPlan(
            schemaVersion: 99,
            createdAt: now,
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq")]
        )
        #expect(throws: RackError.self) {
            try planStore.save(badSchemaPlan, now: now)
        }
        let badTargetPlan = ActionPlan(
            createdAt: now,
            source: .mcp,
            operations: [PlanOperation(engine: .brew, action: .install, target: "--force")]
        )
        #expect(throws: RackError.self) {
            try planStore.save(badTargetPlan, now: now)
        }

        // 2. Valid save writes 0o700 dir + 0o600 file; consume succeeds once and unlinks immediately (anti-replay).
        let validPlan = ActionPlan(
            createdAt: now,
            source: .mcp,
            operations: [
                PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
                PlanOperation(engine: .brew, action: .install, target: "jq"),
            ]
        )
        let savedURL = try planStore.save(validPlan, now: now)
        #expect(UnsafeDarwinBridge.inspectPath(paths.plansDirURL.path).permissions == 0o700)
        #expect(UnsafeDarwinBridge.inspectPath(savedURL.path).permissions == 0o600)

        let consumed = try planStore.consume(planID: validPlan.planID.uuidString.lowercased(), now: now)
        #expect(consumed == validPlan)
        #expect(FileManager.default.fileExists(atPath: savedURL.path) == false)

        // Replay must fail with .planNotFoundOrExpired.
        do {
            _ = try planStore.consume(planID: validPlan.planID.uuidString.lowercased(), now: now)
            Issue.record("Expected replay consumption to fail.")
        } catch .planNotFoundOrExpired {
            // Expected.
        } catch {
            Issue.record("Unexpected error on replay: \(error)")
        }

        // 3. Traversal and malformed plan IDs are rejected with .invalidPlanID.
        for maliciousID in [
            "../evil",
            "../../etc/passwd",
            "not-a-uuid",
            "",
            "\(UUID().uuidString)\n",
            "\(UUID().uuidString)/extra",
        ] {
            do {
                _ = try planStore.consume(planID: maliciousID, now: now)
                Issue.record("Expected invalidPlanID for '\(maliciousID)'.")
            } catch .invalidPlanID {
                // Expected.
            } catch {
                Issue.record("Unexpected error for '\(maliciousID)': \(error)")
            }
        }

        // 4. Expired plan is unlinked on consume and rejected with .planNotFoundOrExpired.
        let expiringPlan = ActionPlan(
            createdAt: now,
            expiresAt: now.addingTimeInterval(60),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .upgrade, target: "ripgrep")]
        )
        let expiringURL = try planStore.save(expiringPlan, now: now)
        do {
            _ = try planStore.consume(
                planID: expiringPlan.planID.uuidString,
                now: now.addingTimeInterval(61)
            )
            Issue.record("Expected expired plan to fail.")
        } catch .planNotFoundOrExpired {
            // Expected.
        } catch {
            Issue.record("Unexpected error on expired plan: \(error)")
        }
        #expect(FileManager.default.fileExists(atPath: expiringURL.path) == false)

        // 5. Foreign-UID owner check rejects file owned by another UID.
        let foreignOwnerPlan = ActionPlan(
            createdAt: now,
            source: .mcp,
            operations: [PlanOperation(engine: .brew, action: .install, target: "bat")]
        )
        let foreignFileURL = try planStore.save(foreignOwnerPlan, now: now)
        let mismatchedUIDStore = PlanStore(
            paths: paths,
            currentUserIDProvider: { UnsafeDarwinBridge.currentUserID() &+ 1 }
        )
        do {
            _ = try mismatchedUIDStore.consume(planID: foreignOwnerPlan.planID.uuidString, now: now)
            Issue.record("Expected planNotFoundOrExpired for foreign UID.")
        } catch .planNotFoundOrExpired {
            // Expected.
        } catch {
            Issue.record("Unexpected error for foreign UID: \(error)")
        }
        try? FileManager.default.removeItem(at: foreignFileURL)

        // 6. Symlinked plan file is rejected on both save and consume with .configSymlinkDetected.
        let symlinkPlanID = UUID()
        let decoyFile = root.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoyFile)
        let symlinkPlanURL = paths.plansDirURL.appendingPathComponent("\(symlinkPlanID.uuidString.lowercased()).json")
        try FileManager.default.createSymbolicLink(at: symlinkPlanURL, withDestinationURL: decoyFile)

        do {
            _ = try planStore.consume(planID: symlinkPlanID.uuidString, now: now)
            Issue.record("Expected configSymlinkDetected on symlink plan consume.")
        } catch .configSymlinkDetected {
            // Expected.
        } catch {
            Issue.record("Unexpected error on symlink consume: \(error)")
        }
        let collidingPlan = ActionPlan(
            planID: symlinkPlanID,
            createdAt: now,
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq")]
        )
        do {
            _ = try planStore.save(collidingPlan, now: now)
            Issue.record("Expected configSymlinkDetected on symlink plan save.")
        } catch .configSymlinkDetected {
            // Expected.
        } catch {
            Issue.record("Unexpected error on symlink save: \(error)")
        }
        try FileManager.default.removeItem(at: symlinkPlanURL)

        // 7. Corrupt JSON & mismatched UUID inside file are still deleted on consume.
        let corruptID = UUID()
        let corruptURL = paths.plansDirURL.appendingPathComponent("\(corruptID.uuidString.lowercased()).json")
        try Data("{broken json".utf8).write(to: corruptURL)
        #expect(throws: RackError.self) {
            _ = try planStore.consume(planID: corruptID.uuidString, now: now)
        }
        #expect(FileManager.default.fileExists(atPath: corruptURL.path) == false)

        let swappedFileID = UUID()
        let innerPlan = ActionPlan(
            planID: UUID(),
            createdAt: now,
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq")]
        )
        let swappedURL = paths.plansDirURL.appendingPathComponent("\(swappedFileID.uuidString.lowercased()).json")
        try ActionPlan.makeJSONEncoder().encode(innerPlan).write(to: swappedURL)
        #expect(throws: RackError.self) {
            _ = try planStore.consume(planID: swappedFileID.uuidString, now: now)
        }
        #expect(FileManager.default.fileExists(atPath: swappedURL.path) == false)

        // 8. Pre-save cleanup removes expired plans, corrupt files, and enforces 50-file LRU cap.
        let alreadyExpired = ActionPlan(
            createdAt: now.addingTimeInterval(-3600),
            expiresAt: now.addingTimeInterval(-10),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq")]
        )
        let expiredSavedURL = try planStore.save(alreadyExpired, now: now.addingTimeInterval(-3600))
        let strayCorruptURL = paths.plansDirURL.appendingPathComponent("stray-corrupt.json")
        try Data("not-json".utf8).write(to: strayCorruptURL)

        var savedIDs: [UUID] = []
        for index in 0..<55 {
            let timestamp = now.addingTimeInterval(Double(index))
            let plan = ActionPlan(
                createdAt: timestamp,
                expiresAt: timestamp.addingTimeInterval(1800),
                source: .cli,
                operations: [PlanOperation(engine: .brew, action: .install, target: "pkg-\(index)")]
            )
            savedIDs.append(plan.planID)
            try planStore.save(plan, now: timestamp)
        }

        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: paths.plansDirURL.path)
            .filter { $0.hasSuffix(".json") }
        #expect(remainingFiles.count == 50)
        #expect(FileManager.default.fileExists(atPath: expiredSavedURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: strayCorruptURL.path) == false)

        // Oldest 5 (0..<5) evicted; newest 50 (5..<55) retained.
        for evictedID in savedIDs.prefix(5) {
            #expect(remainingFiles.contains("\(evictedID.uuidString.lowercased()).json") == false)
        }
        for retainedID in savedIDs.suffix(50) {
            #expect(remainingFiles.contains("\(retainedID.uuidString.lowercased()).json") == true)
        }

        // 9. Symlinked plans/ directory rejected on both save and consume.
        let (root2, paths2) = try makeIsolatedPaths(prefix: "plan-symlink-dir")
        defer { try? FileManager.default.removeItem(at: root2) }
        let targetDir = root2.appendingPathComponent("real-plans", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths2.appSupportDirURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths2.plansDirURL, withDestinationURL: targetDir)

        let symlinkDirPlanStore = PlanStore(paths: paths2)
        #expect(throws: RackError.self) {
            try symlinkDirPlanStore.save(validPlan, now: now)
        }
        #expect(throws: RackError.self) {
            _ = try symlinkDirPlanStore.consume(planID: validPlan.planID.uuidString, now: now)
        }
    }

    // MARK: - CatalogStore Partial Replacement, FTS5 Sanitization, 3-Tier Ranking & Auxiliary Tables

    @Test(
        "CatalogStore replaces one PackageKind atomically without touching the opposite kind and rolls back on failure")
    func partialByKindReplacementAndRollback() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "partial-kind")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        let initialFormulas = (0..<250).map { idx in
            BrewCatalogRecord(kind: .formula, token: "formula-\(idx)", desc: "Formula item \(idx)")
        }
        let initialCasks = [
            BrewCatalogRecord(kind: .cask, token: "coteditor", displayName: "CotEditor", desc: "Text editor"),
            BrewCatalogRecord(
                kind: .cask,
                token: "docker",
                displayName: "Docker Desktop",
                desc: "Container engine",
                hasPkgArtifact: true
            ),
        ]

        #expect(try store.replaceBrewCatalog(kind: .formula, records: initialFormulas, batchSize: 200) == 250)
        #expect(try store.replaceBrewCatalog(kind: .cask, records: initialCasks, batchSize: 200) == 2)
        #expect(try store.catalogCount() == 252)
        #expect(try store.catalogCount(kind: .formula) == 250)
        #expect(try store.catalogCount(kind: .cask) == 2)

        // Replace only formulas -> casks must remain intact!
        let newFormulas = [
            BrewCatalogRecord(kind: .formula, token: "jq", desc: "JSON processor", runtimeOwner: nil),
            BrewCatalogRecord(kind: .formula, token: "node", desc: "JS runtime", runtimeOwner: "vfox"),
        ]
        #expect(try store.replaceBrewCatalog(kind: .formula, records: newFormulas) == 2)
        #expect(try store.catalogCount(kind: .formula) == 2)
        #expect(try store.catalogCount(kind: .cask) == 2)
        #expect(try store.catalogRecord(kind: .cask, token: "coteditor")?.displayName == "CotEditor")
        #expect(try store.catalogRecord(kind: .formula, token: "formula-0") == nil)
        #expect(try store.catalogRecord(kind: .formula, token: "node")?.runtimeOwner == "vfox")

        // Mismatched kind throws and rolls back transaction.
        #expect(throws: RackError.self) {
            try store.replaceBrewCatalog(
                kind: .formula,
                records: [BrewCatalogRecord(kind: .cask, token: "wrong-kind")]
            )
        }
        #expect(try store.catalogCount(kind: .formula) == 2)

        // Mid-stream abort rolls back cleanly without losing existing catalog rows.
        #expect(throws: RackError.self) {
            try store.replaceBrewCatalogInBatches(kind: .cask, batchSize: 1) { consumeChunk in
                try consumeChunk([BrewCatalogRecord(kind: .cask, token: "transient")])
                throw RackError.networkError(detail: "simulated stream abort")
            }
        }
        #expect(try store.catalogCount(kind: .cask) == 2)
        #expect(try store.catalogRecord(kind: .cask, token: "docker")?.hasPkgArtifact == true)
    }

    @Test("CatalogStore FTS5 sanitizer handles special chars/operators and enforces 3-tier ranking with installed join")
    func fts5SanitizationAndThreeTierRanking() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "fts5-rank")
        defer { try? FileManager.default.removeItem(at: root) }

        // Direct FTS5 sanitizer unit assertions.
        #expect(CatalogStore.makeFTS5MatchExpression(for: "") == nil)
        #expect(CatalogStore.makeFTS5MatchExpression(for: "   \t\n  ") == nil)
        #expect(CatalogStore.makeFTS5MatchExpression(for: "+++ --- \"\"\"") == nil)
        #expect(CatalogStore.makeFTS5MatchExpression(for: "c++") == "\"c++\"")
        #expect(CatalogStore.makeFTS5MatchExpression(for: "visual-studio-code") == "\"visual-studio-code\"*")
        #expect(CatalogStore.makeFTS5MatchExpression(for: "python@3.13") == "\"python@3.13\"*")
        #expect(CatalogStore.makeFTS5MatchExpression(for: "AND OR NOT NEAR") == "\"AND\"* \"OR\"* \"NOT\"* \"NEAR\"*")
        #expect(CatalogStore.makeFTS5MatchExpression(for: "foo\"bar") == "\"foo\"\"bar\"*")
        #expect(CatalogStore.makeFTS5MatchExpression(for: "a\u{0000}\u{0007}b") == "\"ab\"*")

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        let formulas: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .formula,
                token: "python@3.13",
                fullName: "homebrew/core/python@3.13",
                displayName: "Python 3.13",
                aliasesText: "python python3",
                oldnamesText: "python313",
                desc: "Interpreted, interactive, object-oriented programming language",
                version: "3.13.2",
                runtimeOwner: "vfox"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "python-lsp-server",
                displayName: "Python LSP Server",
                desc: "Language Server Protocol implementation for Python",
                version: "1.12.0"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "black",
                displayName: "Black Formatter",
                desc: "Uncompromising python code formatter for modern python projects",
                version: "25.1.0"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "c++",
                displayName: "C++ Meta Tool",
                desc: "C++ toolchain wrapper",
                version: "1.0.0"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "c++filt",
                displayName: "C++ Demangler",
                desc: "Demangle C++ symbols",
                version: "2.43"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "gcc",
                displayName: "GNU Compiler Collection",
                aliasesText: "g++,c++-compiler",
                oldnamesText: "legacy-cpp",
                desc: "GNU compiler supporting C and C++",
                version: "14.2.0"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "and-tool",
                displayName: "AND OR NOT Utility",
                desc: "Boolean NEAR operator tester",
                version: "0.1.0"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "shared-name",
                displayName: "Shared Name CLI",
                desc: "CLI utility with shared token",
                version: "1.0.0"
            ),
        ]
        let casks: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .cask,
                token: "visual-studio-code",
                displayName: "Visual Studio Code",
                aliasesText: "vscode code",
                oldnamesText: "vscode-old",
                desc: "Open-source code editor",
                version: "1.99.0"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "python",
                displayName: "Python App",
                desc: "Exact token cask for tier-0 verification",
                version: "3.13.2"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "shared-name",
                displayName: "Shared Name GUI",
                desc: "GUI app with shared token",
                version: "1.0.0"
            ),
        ]

        try store.replaceBrewCatalog(kind: .formula, records: formulas)
        try store.replaceBrewCatalog(kind: .cask, records: casks)
        try store.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "visual-studio-code",
                tap: "homebrew/cask",
                installedVersion: "1.98.0",
                outdated: true,
                appPaths: ["/Applications/Visual Studio Code.app"]
            ),
            InstalledInventoryRecord(
                kind: .formula,
                token: "python@3.13",
                tap: "homebrew/core",
                installedVersion: "3.13.2",
                outdated: false
            ),
        ])

        // 1. 3-tier ranking for "python":
        //    Tier 0: cask:python (exact token)
        //    Tier 1: exact alias "python" (score 0.0) before prefix "python-lsp-server" (score > 1.0)
        //    Tier 2: formula:black (FTS5 BM25 description match)
        let pythonResults = try store.search(query: "python", limit: 10)
        #expect(pythonResults.count >= 4)
        #expect(pythonResults[0].id == "cask:homebrew/cask/python")
        #expect(pythonResults[0].rankTier == 0)
        #expect(pythonResults[1].id == "formula:homebrew/core/python@3.13")
        #expect(pythonResults[1].rankTier == 1)
        #expect(pythonResults[1].isInstalled == true)
        #expect(pythonResults[1].installedVersion == "3.13.2")
        #expect(pythonResults[1].outdated == false)
        #expect(pythonResults[2].id == "formula:homebrew/core/python-lsp-server")
        #expect(pythonResults[2].rankTier == 1)
        #expect(pythonResults[3].id == "formula:homebrew/core/black")
        #expect(pythonResults[3].rankTier == 2)

        // Exact fullName match hits Tier 0.
        let fullNameResults = try store.search(query: "homebrew/core/python@3.13")
        #expect(fullNameResults.first?.id == "formula:homebrew/core/python@3.13")
        #expect(fullNameResults.first?.rankTier == 0)

        // Exact oldnamesText match hits Tier 1.
        let oldnameResults = try store.search(query: "legacy-cpp")
        #expect(oldnameResults.first?.id == "formula:homebrew/core/gcc")
        #expect(oldnameResults.first?.rankTier == 1)

        // Exact visual-studio-code + installed_inventory join check.
        let vscodeResults = try store.search(query: "visual-studio-code")
        #expect(vscodeResults.first?.id == "cask:homebrew/cask/visual-studio-code")
        #expect(vscodeResults.first?.rankTier == 0)
        #expect(vscodeResults.first?.installedVersion == "1.98.0")
        #expect(vscodeResults.first?.outdated == true)

        // Kind filter narrows results cleanly.
        let formulaOnlyPython = try store.search(query: "python", kind: .formula)
        #expect(formulaOnlyPython.allSatisfy { $0.record.kind == .formula })
        #expect(formulaOnlyPython.first?.id == "formula:homebrew/core/python@3.13")

        // Identical token across formula & cask exercises deterministic id tie-breaking.
        let sharedResults = try store.search(query: "shared-name")
        #expect(sharedResults.map(\.id) == ["cask:homebrew/cask/shared-name", "formula:homebrew/core/shared-name"])

        // Special characters & reserved FTS5 operators produce zero syntax errors.
        let cppResults = try store.search(query: "c++")
        #expect(cppResults.first?.record.token == "c++")
        #expect(cppResults.first?.rankTier == 0)
        #expect(cppResults.contains { $0.record.token == "c++filt" && $0.rankTier == 1 })

        let versionedResults = try store.search(query: "python@3.13")
        #expect(versionedResults.first?.record.token == "python@3.13")

        for adversarialQuery in [
            "AND",
            "OR",
            "NOT",
            "NEAR",
            "AND OR NOT NEAR",
            "\"unbalanced",
            "foo\"bar",
            "token:python",
            "^python",
            "(python)",
            "python*",
            "+++",
            "---",
            "   ",
            "visual studio",
        ] {
            _ = try store.search(query: adversarialQuery)
        }

        // Empty query / non-positive limit short-circuit cleanly.
        #expect(try store.search(query: "   ").isEmpty)
        #expect(try store.search(query: "python", limit: 0).isEmpty)
    }

    @Test("CatalogStore auxiliary tables support full CRUD, 12 h freshness checks, and error decoding")
    func catalogAuxiliaryTablesCRUD() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "aux-tables")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)
        let now = Date(timeIntervalSince1970: 1_797_000_000)

        // 1. installed_inventory: full replace, kind-scoped replace, filtering, mismatch error.
        let installedFormula = InstalledInventoryRecord(
            kind: .formula,
            token: "jq",
            tap: "homebrew/core",
            installedVersion: "1.7.1",
            outdated: false,
            updatedAt: now
        )
        let installedCask = InstalledInventoryRecord(
            kind: .cask,
            token: "coteditor",
            tap: "homebrew/cask",
            installedVersion: "5.1.0",
            outdated: true,
            appPaths: ["/Applications/CotEditor.app"],
            updatedAt: now
        )
        try store.replaceInstalledInventory([installedFormula, installedCask])
        #expect(
            try store.listInstalledInventory().map(\.id) == [
                "cask:homebrew/cask/coteditor", "formula:homebrew/core/jq",
            ])
        #expect(try store.listInstalledInventory(kind: .cask) == [installedCask])
        #expect(try store.listInstalledInventory(outdatedOnly: true) == [installedCask])
        #expect(try store.installedRecord(kind: .cask, token: "coteditor") == installedCask)
        #expect(try store.installedRecord(kind: .formula, token: "missing") == nil)

        // Kind-scoped replace preserves opposite kind and rejects mismatch.
        let updatedFormula = InstalledInventoryRecord(
            kind: .formula,
            token: "ripgrep",
            tap: "homebrew/core",
            installedVersion: "14.1.1",
            outdated: false,
            updatedAt: now
        )
        try store.replaceInstalledInventory([updatedFormula], kind: .formula)
        #expect(
            try store.listInstalledInventory().map(\.id) == [
                "cask:homebrew/cask/coteditor", "formula:homebrew/core/ripgrep",
            ])
        #expect(throws: RackError.self) {
            try store.replaceInstalledInventory([installedCask], kind: .formula)
        }

        // 2. vfox_plugins_catalog: replace, list, search with LIKE special chars, lookup.
        let plugins = [
            VfoxPluginRecord(
                name: "nodejs",
                description: "Node.js runtime plugin",
                homepage: "https://nodejs.org",
                manifestURL: "https://example.com/nodejs.json",
                registryURL: "https://version-fox.github.io/vfox-plugins",
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "python",
                description: "Python 100%_managed runtime",
                homepage: "https://python.org",
                manifestURL: "https://example.com/python.json",
                registryURL: "https://version-fox.github.io/vfox-plugins",
                updatedAt: now
            ),
        ]
        try store.replaceVfoxPlugins(plugins)
        #expect(try store.listVfoxPlugins().map(\.name) == ["nodejs", "python"])
        #expect(try store.listVfoxPlugins(query: "node").map(\.name) == ["nodejs"])
        #expect(try store.listVfoxPlugins(query: "100%_").map(\.name) == ["python"])
        #expect(try store.vfoxPlugin(named: "python")?.homepage == "https://python.org")
        #expect(try store.vfoxPlugin(named: "missing") == nil)

        // 3. vfox_versions_cache: 12 h freshness check, stale SWR read, update & delete.
        let cacheKey = VfoxVersionsCacheRecord.makeCacheKey(
            pluginName: "nodejs",
            pluginFingerprint: "fp-1",
            registryURL: "https://version-fox.github.io/vfox-plugins"
        )
        let versionsRecord = VfoxVersionsCacheRecord(
            cacheKey: cacheKey,
            pluginName: "nodejs",
            versions: [
                VfoxAvailableVersionDTO(
                    version: "22.14.0",
                    note: "LTS",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.9.2")]
                ),
                VfoxAvailableVersionDTO(version: "20.18.0", note: nil, addition: nil),
            ],
            fetchedAt: now,
            ttlSeconds: VfoxVersionsCacheRecord.defaultTTLSeconds
        )
        try store.upsertVfoxVersionsCache(versionsRecord)

        let freshHit = try store.vfoxVersionsCache(
            forKey: cacheKey,
            requireFresh: true,
            at: now.addingTimeInterval(3600)
        )
        #expect(freshHit == versionsRecord)

        let after12Hours = now.addingTimeInterval(Double(VfoxVersionsCacheRecord.defaultTTLSeconds) + 1)
        let expiredStrict = try store.vfoxVersionsCache(forKey: cacheKey, requireFresh: true, at: after12Hours)
        #expect(expiredStrict == nil)
        let expiredSWR = try store.vfoxVersionsCache(forKey: cacheKey, requireFresh: false, at: after12Hours)
        #expect(expiredSWR == versionsRecord)

        try store.deleteVfoxVersionsCache(forPlugin: "nodejs")
        #expect(try store.vfoxVersionsCache(forKey: cacheKey) == nil)

        // 4. diagnostics_cache: upsert, update, fetch, list.
        let vulnsSnap = DiagnosticSnapshot(
            source: .brewVulns,
            payloadJSON: "{\"findings\":[]}",
            ok: true,
            updatedAt: now
        )
        let doctorSnap = DiagnosticSnapshot(
            source: .vfoxDoctor,
            payloadJSON: "{\"ok\":false,\"findings\":[{\"id\":\"path\"}]}",
            ok: false,
            updatedAt: now
        )
        try store.upsertDiagnosticSnapshot(vulnsSnap)
        try store.upsertDiagnosticSnapshot(doctorSnap)
        #expect(try store.diagnosticSnapshot(for: .brewVulns) == vulnsSnap)
        #expect(try store.diagnosticSnapshot(for: .brewDoctor) == nil)
        #expect(try store.listDiagnosticSnapshots().map(\.source) == [.brewVulns, .vfoxDoctor])

        // 5. sync_state: upsert with nil & non-nil fields, fetch, list.
        let formulaSync = SyncStateRecord(
            source: .brewFormula,
            endpointURL: "https://formulae.brew.sh/api/formula.json",
            etag: "\"abc123\"",
            lastOKAt: now,
            lastError: nil,
            durationMS: 420,
            recordCount: 7500,
            schemaFallbackUsed: false
        )
        let caskSync = SyncStateRecord(
            source: .brewCask,
            endpointURL: "https://formulae.brew.sh/api/cask.json",
            etag: nil,
            lastOKAt: nil,
            lastError: "offline",
            durationMS: nil,
            recordCount: 0,
            schemaFallbackUsed: true
        )
        try store.upsertSyncState(formulaSync)
        try store.upsertSyncState(caskSync)
        #expect(try store.syncState(for: .brewFormula) == formulaSync)
        #expect(try store.syncState(for: .brewCask) == caskSync)
        #expect(try store.syncState(for: .vfoxRegistry) == nil)
        #expect(try store.listSyncStates().map(\.source) == [.brewCask, .brewFormula])

        // 6. Corrupt JSON / unknown enum rows surface typed RackError.
        try manager.writeCatalog { db in
            try db.execute(
                sql: "UPDATE installed_inventory SET app_paths_json = '{bad' WHERE id = ?",
                arguments: [installedCask.id]
            )
            try db.execute(
                sql: """
                    INSERT INTO vfox_versions_cache (cache_key, plugin_name, versions_json, fetched_at, ttl_seconds)
                    VALUES ('bad-key', 'bad', '{bad', 0.0, 43200)
                    """
            )
            try db.execute(
                sql: """
                    INSERT INTO diagnostics_cache (source, payload_json, ok, updated_at)
                    VALUES ('unknown_diag', '{}', 1, 0.0)
                    """
            )
            try db.execute(
                sql: """
                    INSERT INTO sync_state (source, endpoint_url, record_count, schema_fallback_used)
                    VALUES ('unknown_sync', '', 0, 0)
                    """
            )
        }
        #expect(throws: RackError.self) {
            _ = try store.installedRecord(kind: .cask, token: "coteditor")
        }
        #expect(throws: RackError.self) {
            _ = try store.vfoxVersionsCache(forKey: "bad-key")
        }
        #expect(throws: RackError.self) {
            _ = try store.listDiagnosticSnapshots()
        }
        #expect(throws: RackError.self) {
            _ = try store.listSyncStates()
        }
    }

    // MARK: - 5,000+ Record × 100-Query FTS5 P95 Latency Benchmark & Concurrent Read Safety

    @Test("CatalogStore FTS5 search achieves P95 < 10 ms across 5,200 records and 100 randomized queries")
    func fts5FiveThousandRecordP95LatencyBenchmark() async throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "fts5-bench")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        let domains = ["cli", "dev", "net", "sec", "db", "media", "cloud", "build", "text", "sys"]
        let adjectives = ["fast", "modern", "lightweight", "native", "portable", "secure", "async", "minimal"]
        let nouns = ["compiler", "editor", "proxy", "formatter", "analyzer", "client", "runner", "viewer"]

        var formulas: [BrewCatalogRecord] = []
        formulas.reserveCapacity(3200)
        for index in 0..<3200 {
            let domain = domains[index % domains.count]
            let adj = adjectives[(index / 7) % adjectives.count]
            let noun = nouns[(index / 13) % nouns.count]
            let token = "\(domain)-\(noun)-\(index)"
            formulas.append(
                BrewCatalogRecord(
                    kind: .formula,
                    token: token,
                    displayName: "\(domain.capitalized) \(noun.capitalized) \(index)",
                    aliasesText: index % 25 == 0 ? "\(domain)\(index) alias-\(index)" : "",
                    oldnamesText: index % 40 == 0 ? "old-\(domain)-\(index)" : "",
                    desc: "\(adj.capitalized) \(domain) \(noun) utility for Apple Silicon workflows",
                    version: "1.\(index % 20).\(index % 10)"
                )
            )
        }
        formulas.append(
            BrewCatalogRecord(
                kind: .formula,
                token: "python@3.13",
                displayName: "Python 3.13",
                aliasesText: "python python3",
                desc: "Interpreted programming language",
                version: "3.13.2",
                runtimeOwner: "vfox"
            )
        )
        formulas.append(
            BrewCatalogRecord(
                kind: .formula,
                token: "c++",
                displayName: "C++ Toolchain",
                desc: "C++ compiler wrapper",
                version: "14.2"
            )
        )

        var casks: [BrewCatalogRecord] = []
        casks.reserveCapacity(2000)
        for index in 0..<2000 {
            let domain = domains[(index * 3) % domains.count]
            let noun = nouns[(index * 5) % nouns.count]
            casks.append(
                BrewCatalogRecord(
                    kind: .cask,
                    token: "app-\(domain)-\(noun)-\(index)",
                    displayName: "App \(domain.capitalized) \(noun.capitalized) \(index)",
                    aliasesText: index % 30 == 0 ? "gui\(index)" : "",
                    desc: "Native macOS GUI \(noun) for \(domain) tasks",
                    version: "2.\(index % 15).0",
                    tap: "homebrew/cask",
                    hasPkgArtifact: index % 10 == 0
                )
            )
        }
        casks.append(
            BrewCatalogRecord(
                kind: .cask,
                token: "visual-studio-code",
                displayName: "Visual Studio Code",
                aliasesText: "vscode code",
                desc: "Code editing redefined",
                version: "1.99.0",
                tap: "homebrew/cask"
            )
        )

        try store.replaceBrewCatalog(kind: .formula, records: formulas, batchSize: 200)
        try store.replaceBrewCatalog(kind: .cask, records: casks, batchSize: 200)
        #expect(try store.catalogCount() == 5203)

        let installed = (0..<150).map { idx in
            InstalledInventoryRecord(
                kind: .formula,
                token: "cli-compiler-\(idx * 10)",
                tap: "homebrew/core",
                installedVersion: "1.0.0",
                outdated: idx % 5 == 0
            )
        }
        try store.replaceInstalledInventory(installed)

        // Build 100 deterministic randomized queries mixing exact, prefix, alias, FTS5, and special chars.
        var queries: [String] = []
        queries.reserveCapacity(100)
        var rngState: UInt64 = 0x5EED_CAFE_1234_5678
        func nextRandom() -> Int {
            rngState = rngState &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((rngState >> 33) & 0x7FFF_FFFF)
        }

        let specialQueries = ["visual-studio-code", "python@3.13", "c++", "vscode", "AND", "OR", "NOT", "NEAR"]
        for index in 0..<100 {
            switch index % 5 {
            case 0:
                let r = nextRandom() % 3200
                let d = domains[r % domains.count]
                let n = nouns[(r / 13) % nouns.count]
                queries.append("\(d)-\(n)-\(r)")
            case 1:
                let r = nextRandom() % 2000
                let d = domains[(r * 3) % domains.count]
                queries.append("app-\(d)")
            case 2:
                let r = (nextRandom() % 120) * 25
                queries.append("alias-\(r)")
            case 3:
                let adj = adjectives[nextRandom() % adjectives.count]
                let noun = nouns[nextRandom() % nouns.count]
                queries.append("\(adj) \(noun)")
            default:
                queries.append(specialQueries[index % specialQueries.count])
            }
        }

        // Warm up SQLite page cache once before measuring steady-state queries.
        _ = try store.search(query: "visual-studio-code")

        let clock = ContinuousClock()
        var durationsMS: [Double] = []
        durationsMS.reserveCapacity(100)

        for query in queries {
            let start = clock.now
            let results = try store.search(query: query, limit: 20)
            let elapsed = start.duration(to: clock.now)
            let ms =
                Double(elapsed.components.seconds) * 1000.0
                + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
            durationsMS.append(ms)
            if query == "visual-studio-code" || query == "python@3.13" || query == "c++" {
                #expect(!results.isEmpty)
            }
        }

        durationsMS.sort()
        let p50MS = durationsMS[durationsMS.count / 2]
        let p95Index = Int(ceil(Double(durationsMS.count) * 0.95)) - 1
        let p95MS = durationsMS[min(max(0, p95Index), durationsMS.count - 1)]
        let maxMS = durationsMS.last ?? 0
        let p50Text = p50MS.formatted(.number.precision(.fractionLength(3)))
        let p95Text = p95MS.formatted(.number.precision(.fractionLength(3)))
        let maxText = maxMS.formatted(.number.precision(.fractionLength(3)))
        let isTSan = Self.isRunningUnderThreadSanitizer()
        let maxP95MS = isTSan ? 100.0 : 10.0
        let summary =
            "[Benchmark] FTS5 5,203 records x 100 queries: "
            + "P50=\(p50Text) ms, P95=\(p95Text) ms, max=\(maxText) ms "
            + "(bound=\(maxP95MS) ms, tsan=\(isTSan))\n"
        FileHandle.standardError.write(Data(summary.utf8))
        #expect(p95MS < maxP95MS, "FTS5 5,203-record P95 latency was \(p95MS) ms (expected < \(maxP95MS) ms)")

        // Exercise concurrent reads under Swift 6 strict concurrency / TSan.
        let readOnlyManager = try DatabaseManager(paths: paths, readonly: true)
        defer { try? readOnlyManager.closeAll() }
        let readOnlyStore = CatalogStore(databaseManager: readOnlyManager)

        try await withThrowingTaskGroup(of: Int.self) { group in
            for query in queries.prefix(16) {
                group.addTask {
                    try readOnlyStore.search(query: query, limit: 10).count
                }
            }
            var totalHits = 0
            for try await count in group {
                totalHits += count
            }
            #expect(totalHits > 0)
        }
    }

    // MARK: - Concurrency, Reentrancy, Edge-Case & CodeRabbit Regression Tests

    @Test("DatabaseManager rejects reentrant closeAll from callbacks and serializes concurrent closeAll & fresh init")
    func databaseManagerReentrancyAndConcurrency() async throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "db-reentrant")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Concurrent fresh DatabaseManager initializers serialize state.db migration cleanly via file lock.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let concurrentManager = try DatabaseManager(paths: paths, readonly: false)
                    let store = StateStore(databaseManager: concurrentManager)
                    _ = try store.uiViewMode()
                    try concurrentManager.closeAll()
                }
            }
            try await group.waitForAll()
        }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        let catalogStore = CatalogStore(databaseManager: manager)
        try catalogStore.replaceBrewCatalog(
            kind: .formula,
            records: [BrewCatalogRecord(kind: .formula, token: "jq", desc: "JSON processor")]
        )

        // 2. Reentrant closeAll() inside replaceBrewCatalogInBatches / readState throws cleanly without crashing.
        do {
            try catalogStore.replaceBrewCatalogInBatches(kind: .formula) { consumeChunk in
                try consumeChunk([BrewCatalogRecord(kind: .formula, token: "temp", desc: "Temp")])
                try manager.closeAll()
            }
            Issue.record("Expected reentrant closeAll() inside replaceBrewCatalogInBatches to fail.")
        } catch .databaseError {
            // Expected; transaction rolled back and pools stayed open.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(manager.isCatalogReady == true)
        #expect(try catalogStore.catalogRecord(kind: .formula, token: "jq") != nil)

        do {
            _ = try manager.readState { _ in
                try manager.closeAll()
            }
            Issue.record("Expected reentrant closeAll() inside readState to fail.")
        } catch .databaseError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(manager.isStateReady == true)

        // 3. Concurrent closeAll() callers wait cleanly until shutdown completes.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try manager.closeAll()
                }
            }
            try await group.waitForAll()
        }
        #expect(manager.isStateReady == false)
        #expect(manager.isCatalogReady == false)
    }

    @Test("StateStore protects manual aliases from ID collision and preserves whitespace in recent project paths")
    func stateStoreManualCollisionAndRecentProjectSpaces() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "state-regressions")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = StateStore(databaseManager: manager)
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)

        let manualAlias = LaunchAlias(
            id: "shared-manual-id",
            alias: "ed",
            targetPath: "/Applications/Easydict.app",
            origin: .manual,
            createdAt: t0,
            updatedAt: t0
        )
        let existingAuto = LaunchAlias(
            id: "existing-auto-id",
            alias: "ce",
            targetPath: "/Applications/CotEditor.app",
            caskToken: "coteditor",
            origin: .autoCask,
            createdAt: t0,
            updatedAt: t0
        )
        try store.upsertLaunchAlias(manualAlias)
        try store.upsertLaunchAlias(existingAuto)

        // Incoming autoCask alias reusing manualAlias.id must fail and roll back without touching existing rows.
        let collidingAuto = LaunchAlias(
            id: manualAlias.id,
            alias: "newauto",
            targetPath: "/Applications/Keka.app",
            caskToken: "keka",
            origin: .autoCask,
            createdAt: t0,
            updatedAt: t0
        )
        do {
            try store.replaceAutoCaskAliases([collidingAuto])
            Issue.record("Expected replaceAutoCaskAliases to reject colliding manual ID.")
        } catch .databaseError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(try store.listLaunchAliases(origin: .manual) == [manualAlias])
        #expect(try store.listLaunchAliases(origin: .autoCask) == [existingAuto])

        // Recent projects preserve exact paths with leading/trailing spaces for round-trip and removal.
        let spacedPath = "/tmp/project with trailing space "
        try store.recordRecentProject(path: spacedPath, openedAt: t0)
        #expect(try store.listRecentProjects().map(\.path) == [spacedPath])
        try store.removeRecentProject(path: spacedPath)
        #expect(try store.listRecentProjects().isEmpty)
    }

    @Test("PlanStore preserves sub-second expiry, handles replacement/symlink at cap, and serializes concurrent saves")
    func planStoreSubsecondAndQuotaRegressions() async throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "plan-regressions")
        defer { try? FileManager.default.removeItem(at: root) }

        let planStore = PlanStore(paths: paths, maxStoredPlans: 4)

        // 1. Sub-second expiry precision: expiring at .750 succeeds when consumed at .500.
        let createdAt = Date(timeIntervalSince1970: 1_797_000_000.250)
        let expiresAt = Date(timeIntervalSince1970: 1_797_000_060.750)
        let subsecondPlan = ActionPlan(
            createdAt: createdAt,
            expiresAt: expiresAt,
            source: .mcp,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq")]
        )
        try planStore.save(subsecondPlan, now: createdAt)
        let consumedSubsecond = try planStore.consume(
            planID: subsecondPlan.planID.uuidString,
            now: Date(timeIntervalSince1970: 1_797_000_060.500)
        )
        #expect(consumedSubsecond.planID == subsecondPlan.planID)

        // 2. Backwards compatibility with legacy whole-second ISO-8601 files encoded by ActionPlan.makeJSONEncoder().
        let legacyNow = Date(timeIntervalSince1970: 1_797_000_100)
        let legacyPlan = ActionPlan(
            createdAt: legacyNow,
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "ripgrep")]
        )
        let legacyURL = paths.plansDirURL.appendingPathComponent("\(legacyPlan.planID.uuidString.lowercased()).json")
        try ActionPlan.makeJSONEncoder().encode(legacyPlan).write(to: legacyURL)
        let consumedLegacy = try planStore.consume(planID: legacyPlan.planID.uuidString, now: legacyNow)
        #expect(consumedLegacy == legacyPlan)

        // 3. Re-saving an existing planID at capacity does NOT evict any other valid plan.
        var capPlans: [ActionPlan] = []
        for idx in 0..<4 {
            let ts = legacyNow.addingTimeInterval(Double(idx))
            let plan = ActionPlan(
                createdAt: ts,
                expiresAt: ts.addingTimeInterval(1800),
                source: .cli,
                operations: [PlanOperation(engine: .brew, action: .install, target: "pkg-\(idx)")]
            )
            capPlans.append(plan)
            try planStore.save(plan, now: ts)
        }
        let updatedSecond = ActionPlan(
            planID: capPlans[1].planID,
            createdAt: legacyNow.addingTimeInterval(10),
            expiresAt: legacyNow.addingTimeInterval(1810),
            source: .mcp,
            operations: [PlanOperation(engine: .brew, action: .upgrade, target: "pkg-1")]
        )
        try planStore.save(updatedSecond, now: legacyNow.addingTimeInterval(10))
        let filesAfterReplace = Set(
            try FileManager.default.contentsOfDirectory(atPath: paths.plansDirURL.path)
                .filter { $0.hasSuffix(".json") }
        )
        #expect(filesAfterReplace.count == 4)
        for plan in capPlans {
            #expect(filesAfterReplace.contains("\(plan.planID.uuidString.lowercased()).json"))
        }

        // 4. Rejected save to a symlinked target at capacity must NOT evict any existing valid plan.
        let symlinkID = UUID()
        let decoy = root.appendingPathComponent("decoy-plan.json")
        try Data("{}".utf8).write(to: decoy)
        let symlinkURL = paths.plansDirURL.appendingPathComponent("\(symlinkID.uuidString.lowercased()).json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: decoy)
        let symlinkPlan = ActionPlan(
            planID: symlinkID,
            createdAt: legacyNow.addingTimeInterval(20),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "bat")]
        )
        do {
            try planStore.save(symlinkPlan, now: legacyNow.addingTimeInterval(20))
            Issue.record("Expected configSymlinkDetected on symlinked target save.")
        } catch .configSymlinkDetected {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        try FileManager.default.removeItem(at: symlinkURL)
        let filesAfterRejectedSave = Set(
            try FileManager.default.contentsOfDirectory(atPath: paths.plansDirURL.path)
                .filter { $0.hasSuffix(".json") }
        )
        #expect(filesAfterRejectedSave == filesAfterReplace)

        // 5. Concurrent saves serialize via .plans.lock and never exceed maxStoredPlans.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<16 {
                group.addTask {
                    let ts = legacyNow.addingTimeInterval(100 + Double(idx))
                    let plan = ActionPlan(
                        createdAt: ts,
                        expiresAt: ts.addingTimeInterval(1800),
                        source: .cli,
                        operations: [PlanOperation(engine: .brew, action: .install, target: "conc-\(idx)")]
                    )
                    try planStore.save(plan, now: ts)
                }
            }
            try await group.waitForAll()
        }
        let finalJSONFiles = try FileManager.default.contentsOfDirectory(atPath: paths.plansDirURL.path)
            .filter { $0.hasSuffix(".json") }
        #expect(finalJSONFiles.count == 4)
    }

    @Test("CatalogStore exact alias match is not crowded out by >40 non-exact alias competitors")
    func catalogExactAliasNotCrowdedOutByCompetitors() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "alias-priority")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        var formulas: [BrewCatalogRecord] = (0..<55).map { idx in
            BrewCatalogRecord(
                kind: .formula,
                token: "competitor-\(idx)",
                displayName: "Competitor \(idx)",
                aliasesText: "foo-bar",
                desc: "Short desc"
            )
        }
        // Long description degrades BM25 score relative to the 55 short-desc competitors,
        // so exact alias filtering MUST occur before LIMIT on the Tier-1 alias query.
        let longDescription = Array(repeating: "verbose documentation words", count: 80).joined(separator: " ")
        formulas.append(
            BrewCatalogRecord(
                kind: .formula,
                token: "target-exact-alias-tool",
                displayName: "Target Tool",
                aliasesText: "other,bar",
                desc: longDescription
            )
        )
        try store.replaceBrewCatalog(kind: .formula, records: formulas)

        let results = try store.search(query: "bar", limit: 10)
        #expect(results.first?.record.token == "target-exact-alias-tool")
        #expect(results.first?.rankTier == 1)
        #expect(results.first?.score == 0.0)

        // Also verify kind-scoped exact alias search hits the kindClause branch cleanly.
        let formulaResults = try store.search(query: "bar", kind: .formula, limit: 10)
        #expect(formulaResults.first?.record.token == "target-exact-alias-tool")
        #expect(formulaResults.first?.rankTier == 1)
    }

    @Test("CatalogStore search applies installed/outdated status filter in SQL before LIMIT")
    func catalogSearchStatusFilterBeforeLimit() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "status-filter-limit")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        var formulae: [BrewCatalogRecord] = (0..<70).map { idx in
            BrewCatalogRecord(
                kind: .formula,
                token: "json-tool-\(idx)",
                displayName: "JSON Tool \(idx)",
                aliasesText: "jsonhelper",
                desc: "Fast JSON tool"
            )
        }
        // Long description yields worse BM25 than the 70 uninstalled competitors.
        let verboseDesc = Array(repeating: "documentation narrative", count: 60).joined(separator: " ") + " json"
        formulae.append(
            BrewCatalogRecord(
                kind: .formula,
                token: "my-installed-json",
                displayName: "My Installed JSON",
                aliasesText: "jsonhelper",
                desc: verboseDesc,
                version: "2.0.0"
            )
        )
        formulae.append(
            BrewCatalogRecord(
                kind: .formula,
                token: "my-outdated-json",
                displayName: "My Outdated JSON",
                desc: verboseDesc,
                version: "3.0.0"
            )
        )
        try store.replaceBrewCatalog(kind: .formula, records: formulae)

        // Include an inventory-only custom tap package matching "json".
        try store.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .formula,
                token: "my-installed-json",
                tap: "homebrew/core",
                installedVersion: "2.0.0",
                outdated: false
            ),
            InstalledInventoryRecord(
                kind: .formula,
                token: "my-outdated-json",
                tap: "homebrew/core",
                installedVersion: "2.5.0",
                outdated: true
            ),
            InstalledInventoryRecord(
                kind: .formula,
                token: "custom-tap-json",
                tap: "acme/tap",
                installedVersion: "1.0.0",
                outdated: true
            ),
        ])

        let installedMatches = try store.search(query: "json", statusFilter: .installedOnly, limit: 10)
        #expect(installedMatches.count == 3)
        let allResultsInstalled = installedMatches.allSatisfy { $0.isInstalled }
        #expect(allResultsInstalled)
        #expect(
            Set(installedMatches.map(\.record.token)) == ["my-installed-json", "my-outdated-json", "custom-tap-json"])

        let outdatedMatches = try store.search(query: "json", kind: .formula, statusFilter: .outdatedOnly, limit: 10)
        #expect(outdatedMatches.count == 2)
        let allResultsOutdated = outdatedMatches.allSatisfy { $0.outdated }
        #expect(allResultsOutdated)
        #expect(Set(outdatedMatches.map(\.record.token)) == ["my-outdated-json", "custom-tap-json"])

        let exactTap = try store.search(query: "custom-tap-json", statusFilter: .installedOnly, limit: 5)
        #expect(exactTap.first?.record.token == "custom-tap-json")
        #expect(exactTap.first?.rankTier == 0)

        let prefixTap = try store.search(query: "custom-tap", statusFilter: .installedOnly, limit: 5)
        #expect(prefixTap.first?.record.token == "custom-tap-json")
        #expect(prefixTap.first?.rankTier == 1)

        // Alias search with statusFilter must return installed alias match even with 70 uninstalled competitors.
        let aliasInstalled = try store.search(query: "jsonhelper", statusFilter: .installedOnly, limit: 5)
        #expect(aliasInstalled.map(\.record.token) == ["my-installed-json"])
    }

    @Test("CatalogStore listInstalledWithCatalogMetadata batches LEFT JOIN and preserves inventory-only items")
    func listInstalledWithCatalogMetadataEnrichesAndPreservesInventoryOnly() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "installed-batched")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? manager.closeAll() }
        let store = CatalogStore(databaseManager: manager)

        try store.replaceBrewCatalog(
            kind: .formula,
            records: [
                BrewCatalogRecord(
                    kind: .formula,
                    token: "jq",
                    displayName: "jq",
                    desc: "Lightweight JSON processor",
                    version: "1.7.1"
                )
            ]
        )
        try store.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .formula,
                token: "jq",
                tap: "homebrew/core",
                installedVersion: "1.7.1",
                outdated: false
            ),
            InstalledInventoryRecord(
                kind: .formula,
                token: "node@22",
                tap: "acme/custom",
                installedVersion: "22.14.0",
                outdated: true
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "custom-app",
                tap: "acme/cask",
                installedVersion: "1.2.0",
                outdated: true
            ),
        ])

        let all = try store.listInstalledWithCatalogMetadata()
        #expect(all.count == 3)

        let jq = try #require(all.first { $0.record.token == "jq" })
        #expect(jq.record.desc == "Lightweight JSON processor")
        #expect(jq.installedVersion == "1.7.1")
        #expect(!jq.outdated)

        let nodeTap = try #require(all.first { $0.record.token == "node@22" })
        #expect(nodeTap.record.tap == "acme/custom")
        #expect(nodeTap.record.runtimeOwner == "vfox")
        #expect(nodeTap.outdated)

        let customCask = try #require(all.first { $0.record.token == "custom-app" })
        #expect(customCask.record.kind == .cask)
        #expect(customCask.record.runtimeOwner == nil)

        let outdatedCasks = try store.listInstalledWithCatalogMetadata(kind: .cask, outdatedOnly: true)
        #expect(outdatedCasks.map(\.record.token) == ["custom-app"])
    }

    @Test("state.db v1 -> v2 migration preserves user tables, imports and cleans legacy JSON, and is idempotent")
    func stateDBV1ToV2MigrationAndLegacyImport() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "state-v2-migrate")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.appSupportDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)

        // Seed a real v1 state.db with rows across all 4 durable tables.
        let seedPool = try DatabasePool(path: paths.stateDBURL.path)
        var v1Migrator = DatabaseMigrator()
        v1Migrator.registerMigration("v1_initial_state") { db in
            try db.execute(
                sql: """
                    CREATE TABLE app_preferences (
                        key TEXT PRIMARY KEY,
                        value_json TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE TABLE launch_aliases (
                        id TEXT PRIMARY KEY,
                        alias TEXT NOT NULL UNIQUE,
                        target_path TEXT NOT NULL,
                        bundle_id TEXT,
                        cask_token TEXT,
                        origin TEXT NOT NULL CHECK (origin IN ('autoCask', 'manual')),
                        enabled INTEGER NOT NULL DEFAULT 1,
                        sync_terminal_func INTEGER NOT NULL DEFAULT 1,
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX idx_launch_aliases_cask_token ON launch_aliases(cask_token);
                    CREATE TABLE shell_entries (
                        id TEXT PRIMARY KEY,
                        kind TEXT NOT NULL CHECK (kind IN ('env', 'alias', 'presetInit')),
                        name TEXT NOT NULL,
                        value TEXT NOT NULL,
                        preset_id TEXT,
                        enabled INTEGER NOT NULL DEFAULT 1,
                        sort_order INTEGER NOT NULL DEFAULT 0,
                        UNIQUE(kind, name)
                    );
                    CREATE TABLE recent_projects (
                        path TEXT PRIMARY KEY,
                        last_opened_at REAL NOT NULL
                    );
                    """
            )
            try db.execute(
                sql: "INSERT INTO app_preferences VALUES ('ui.viewMode', '\"advanced\"', 100.0)"
            )
            try db.execute(
                sql: """
                    INSERT INTO launch_aliases VALUES (
                        'alias-1', 'ce', '/Applications/CotEditor.app', 'com.coteditor.CotEditor',
                        'coteditor', 'autoCask', 1, 1, 100.0, 100.0
                    )
                    """
            )
            try db.execute(
                sql: "INSERT INTO shell_entries VALUES ('sh-1', 'alias', 'll', 'eza -la', NULL, 1, 0)"
            )
            try db.execute(
                sql: "INSERT INTO recent_projects VALUES ('/tmp/demo-project', 100.0)"
            )
        }
        try v1Migrator.migrate(seedPool)
        try seedPool.close()

        // Seed legacy JSON files in both cachesDirURL (live VfoxService location) and appSupportDirURL.
        let cacheCustomURL = paths.cachesDirURL.appendingPathComponent("vfox_custom_plugins.json")
        let cachePendingURL = paths.cachesDirURL.appendingPathComponent("vfox_pending_global.json")
        let supportCustomURL = paths.appSupportDirURL.appendingPathComponent("vfox_custom_plugins.json")
        let supportPendingURL = paths.appSupportDirURL.appendingPathComponent("vfox_pending_global.json")
        try Data("[\"NodeJS\",\"  custom-tool \",\"\"]".utf8).write(to: cacheCustomURL)
        try Data("{\"NodeJS\":\"22.14.0\",\"python\":\"3.13.2\",\"blank\":\"  \"}".utf8).write(to: cachePendingURL)
        try Data("[\"legacy-support-plugin\"]".utf8).write(to: supportCustomURL)
        try Data("{\"go\":\"1.24.0\",\"NodeJS\":\"20.0.0\"}".utf8).write(to: supportPendingURL)

        // Open via DatabaseManager to execute v2_provenance_and_pending.
        let manager = try DatabaseManager(paths: paths, readonly: false)
        let stateStore = StateStore(databaseManager: manager)
        #expect(try stateStore.uiViewMode() == .advanced)
        #expect(try stateStore.listLaunchAliases().map(\.alias) == ["ce"])
        #expect(try stateStore.listShellEntries().map(\.id) == ["sh-1"])
        #expect(try stateStore.listRecentProjects().map(\.path) == ["/tmp/demo-project"])

        let provenanceRows =
            try manager.readState { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT plugin_name, source_kind, source_url, trusted_tree_sha256, verified_at
                        FROM vfox_plugin_provenance
                        ORDER BY plugin_name ASC
                        """
                )
            } ?? []
        #expect(
            provenanceRows.map { $0["plugin_name"] as String } == ["custom-tool", "legacy-support-plugin", "nodejs"])
        for row in provenanceRows {
            #expect((row["source_kind"] as String) == "custom")
            #expect(row["source_url"] as String? == nil)
            #expect(row["trusted_tree_sha256"] as String? == nil)
            #expect((row["verified_at"] as Double) > 0)
        }

        let pendingRows =
            try manager.readState { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT plugin_name, version FROM vfox_pending_global ORDER BY plugin_name ASC"
                )
            } ?? []
        #expect(pendingRows.map { $0["plugin_name"] as String } == ["go", "nodejs", "python"])
        // Live cachesDirURL overrides appSupportDirURL on conflict.
        let nodePending = pendingRows.first { ($0["plugin_name"] as String) == "nodejs" }
        #expect((nodePending?["version"] as String?) == "22.14.0")

        // All imported legacy JSON files were deleted after commit.
        #expect(!FileManager.default.fileExists(atPath: cacheCustomURL.path))
        #expect(!FileManager.default.fileExists(atPath: cachePendingURL.path))
        #expect(!FileManager.default.fileExists(atPath: supportCustomURL.path))
        #expect(!FileManager.default.fileExists(atPath: supportPendingURL.path))

        // Insert an official provenance entry and place a stray legacy file; re-opening must be idempotent.
        try manager.writeState { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO vfox_plugin_provenance
                    VALUES ('nodejs', 'official', 'https://example.com', 'abc123', 200.0)
                    """
            )
        }
        try manager.closeAll()

        let strayCustomURL = paths.cachesDirURL.appendingPathComponent("vfox_custom_plugins.json")
        try Data("[\"nodejs\",\"should-not-import\"]".utf8).write(to: strayCustomURL)

        let reopened = try DatabaseManager(paths: paths, readonly: false)
        defer { try? reopened.closeAll() }
        let nodeSource =
            try reopened.readState { db in
                try String.fetchOne(
                    db,
                    sql: "SELECT source_kind FROM vfox_plugin_provenance WHERE plugin_name = 'NODEJS'"
                )
            } ?? nil
        let importedStray =
            try reopened.readState { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM vfox_plugin_provenance WHERE plugin_name = 'should-not-import'"
                )
            } ?? -1
        #expect(nodeSource == "official")
        #expect(importedStray == 0)
        #expect(FileManager.default.fileExists(atPath: strayCustomURL.path))
    }

    @Test("state.db v2 migration keeps legacy JSON files untouched if the transaction rolls back")
    func stateDBV2MigrationRollbackPreservesLegacyFiles() throws {
        let (root, paths) = try makeIsolatedPaths(prefix: "state-v2-rollback")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.appSupportDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)

        // Create a conflicting pre-existing table so v2 migration fails and rolls back.
        let pool = try DatabasePool(path: paths.stateDBURL.path)
        var v1Migrator = DatabaseMigrator()
        v1Migrator.registerMigration("v1_initial_state") { db in
            try db.execute(sql: "CREATE TABLE vfox_plugin_provenance (bad INTEGER PRIMARY KEY)")
        }
        try v1Migrator.migrate(pool)
        try pool.close()

        let legacyFile = paths.cachesDirURL.appendingPathComponent("vfox_custom_plugins.json")
        try Data("[\"nodejs\"]".utf8).write(to: legacyFile)

        #expect(throws: RackError.self) {
            _ = try DatabaseManager(paths: paths, readonly: false)
        }
        #expect(FileManager.default.fileExists(atPath: legacyFile.path))
    }
}

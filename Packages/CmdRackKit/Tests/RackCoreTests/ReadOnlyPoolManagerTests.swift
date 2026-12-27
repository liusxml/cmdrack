import Foundation
import GRDB
import Testing

@testable import RackCore

private func makePoolTestEnv() throws -> (URL, AppPaths) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-ropool-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, AppPaths.isolated(root: root))
}

@Suite("ReadOnlyPoolManager Tests")
struct ReadOnlyPoolManagerTests {
    @Test("Cold start returns nil gracefully, enforces maximumReaderCount == 2, and caches unchanged fingerprint")
    func coldStartAndCachedFingerprintReuse() throws {
        let (root, paths) = try makePoolTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let poolMgr = ReadOnlyPoolManager(paths: paths)
        #expect(ReadOnlyPoolManager.maximumReaderCount == 2)
        #expect(!poolMgr.isCatalogReady)
        #expect(!poolMgr.isStateReady)

        try poolMgr.withStores { _, _, catReady, stateReady in
            #expect(!catReady)
            #expect(!stateReady)
        }
        #expect(poolMgr.reopenCount == 0)

        let writer = try DatabaseManager(paths: paths, readonly: false)
        let catalog = CatalogStore(databaseManager: writer)
        let state = StateStore(databaseManager: writer)
        try catalog.brewCatalog.upsert(BrewCatalogRecord(kind: .formula, token: "jq", version: "1.7.1"))
        try state.setUIViewMode(.advanced)

        #expect(poolMgr.isCatalogReady)
        #expect(poolMgr.isStateReady)
        let opensAfterInit = poolMgr.reopenCount
        #expect(opensAfterInit == 2)

        // Repeated reads with unchanged main + -wal fingerprint reuse cached pools (0 reopens).
        for _ in 0..<5 {
            let (catReady, stateReady, count, mode) = try poolMgr.withStores {
                (cat, st, catReady, stateReady) throws(RackError) in
                (catReady, stateReady, try cat.brewCatalog.count(kind: .formula), try st.uiViewMode())
            }
            #expect(catReady)
            #expect(stateReady)
            #expect(count == 1)
            #expect(mode == .advanced)
        }
        #expect(poolMgr.reopenCount == opensAfterInit)

        // Rejects writes on read-only pools.
        #expect(throws: RackError.self) {
            try poolMgr.withStores { (cat, _, _, _) throws(RackError) in
                try cat.brewCatalog.upsert(BrewCatalogRecord(kind: .formula, token: "evil", version: "1.0"))
            }
        }

        poolMgr.closeAll()
        try writer.closeAll()
    }

    @Test("Joint main+WAL lstat fingerprint detects in-place WAL updates before checkpoint and unlink/recreate")
    func hotReconnectOnWALUpdateAndUnlinkRecreate() throws {
        let (root, paths) = try makePoolTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        var writer = try DatabaseManager(paths: paths, readonly: false)
        try CatalogStore(databaseManager: writer).brewCatalog.upsert(
            BrewCatalogRecord(kind: .formula, token: "jq", version: "1.7.1")
        )
        try StateStore(databaseManager: writer).setUIViewMode(.recommended)

        let poolMgr = ReadOnlyPoolManager(paths: paths)
        let initial = try poolMgr.withStores { (cat, st, catReady, stateReady) throws(RackError) in
            (catReady && stateReady, try cat.brewCatalog.count(kind: .formula), try st.uiViewMode())
        }
        #expect(initial.0)
        #expect(initial.1 == 1)
        #expect(initial.2 == .recommended)
        let fpBefore = try #require(poolMgr.currentCatalogFingerprint())
        let opensBefore = poolMgr.reopenCount

        // In-place WAL write WITHOUT checkpointing or changing catalog.db inode!
        try CatalogStore(databaseManager: writer).brewCatalog.upsert(
            BrewCatalogRecord(kind: .formula, token: "ripgrep", version: "14.1.1")
        )
        try StateStore(databaseManager: writer).setUIViewMode(.advanced)
        let fpAfterWAL = try #require(ReadOnlyPoolManager.jointFingerprint(for: paths.catalogDBURL))
        #expect(fpAfterWAL.mainInode == fpBefore.mainInode)
        #expect(fpAfterWAL != fpBefore)

        let updated = try poolMgr.withStores { (cat, st, _, _) throws(RackError) in
            (try cat.brewCatalog.count(kind: .formula), try st.uiViewMode())
        }
        #expect(updated.0 == 2)
        #expect(updated.1 == .advanced)
        #expect(poolMgr.reopenCount > opensBefore)

        // Simulate Clean Managed Data: close writer, unlink catalog.db + -wal/-shm, recreate fresh DB.
        let opensBeforeRecreate = poolMgr.reopenCount
        try writer.closeAll()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: paths.catalogDBURL.path + suffix)
        }
        let afterDeleteReady = try poolMgr.withStores { (_, _, catReady, _) throws(RackError) in catReady }
        #expect(!afterDeleteReady)

        writer = try DatabaseManager(paths: paths, readonly: false)
        try CatalogStore(databaseManager: writer).brewCatalog.upsert(
            BrewCatalogRecord(kind: .formula, token: "fd", version: "10.0.0")
        )
        let recreated = try poolMgr.withStores { (cat, _, catReady, _) throws(RackError) in
            (
                catReady, try cat.brewCatalog.count(kind: .formula),
                try cat.brewCatalog.record(kind: .formula, token: "fd") != nil
            )
        }
        #expect(recreated.0)
        #expect(recreated.1 == 1)
        #expect(recreated.2)
        #expect(poolMgr.reopenCount > opensBeforeRecreate)

        poolMgr.closeAll()
        try writer.closeAll()
    }

    @Test("Mismatched catalog.db user_version returns catalogReady == false gracefully")
    func schemaMismatchDegradesGracefully() throws {
        let (root, paths) = try makePoolTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)
        let rawPool = try DatabasePool(path: paths.catalogDBURL.path)
        try rawPool.write { db in
            try db.execute(sql: "PRAGMA user_version = 1")
            try db.execute(sql: "CREATE TABLE legacy (id TEXT PRIMARY KEY)")
        }
        try rawPool.close()

        let poolMgr = ReadOnlyPoolManager(paths: paths)
        #expect(!poolMgr.isCatalogReady)
        try poolMgr.withStores { _, _, catReady, _ in
            #expect(!catReady)
        }
        poolMgr.closeAll()
    }

    @Test("Steady-state joint-WAL lstat + cached read meets P95 < 5 ms")
    func steadyStateReadLatency() throws {
        let (root, paths) = try makePoolTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let writer = try DatabaseManager(paths: paths, readonly: false)
        try CatalogStore(databaseManager: writer).brewCatalog.upsert(
            BrewCatalogRecord(kind: .formula, token: "jq", desc: "JSON tool", version: "1.7.1")
        )
        try StateStore(databaseManager: writer).setUIViewMode(.recommended)
        defer { try? writer.closeAll() }

        let poolMgr = ReadOnlyPoolManager(paths: paths)
        defer { poolMgr.closeAll() }
        // Warm up cached read-only pools.
        _ = try poolMgr.withStores { (cat, _, _, _) throws(RackError) in
            try cat.brewCatalog.count(kind: .formula)
        }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(50)
        for _ in 0..<50 {
            let start = clock.now
            let count = try poolMgr.withStores { (cat, _, _, _) throws(RackError) in
                try cat.brewCatalog.count(kind: .formula)
            }
            let elapsed = start.duration(to: clock.now)
            let ms =
                Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
            samples.append(ms)
            #expect(count == 1)
        }
        let sorted = samples.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)]
        let isSanitized = ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("tsan") == true
        let limitMS = isSanitized ? 20.0 : 5.0
        #expect(p95 < limitMS)
    }

    @Test("Corrupt and non-WAL catalog.db degrade gracefully in ReadOnlyPoolManager and DatabaseManager")
    func corruptAndNonWALCatalogDegradeGracefully() throws {
        let (root, paths) = try makePoolTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: paths.cachesDirURL, withIntermediateDirectories: true)

        // 1. Corrupt catalog.db bytes.
        try Data("not-a-sqlite-database".utf8).write(to: paths.catalogDBURL)
        let poolMgr = ReadOnlyPoolManager(paths: paths)
        defer { poolMgr.closeAll() }
        #expect(!poolMgr.isCatalogReady)
        try poolMgr.withStores { _, _, catReady, _ in
            #expect(!catReady)
        }
        let roDB = try DatabaseManager(paths: paths, readonly: true)
        #expect(!roDB.isCatalogReady)
        try roDB.closeAll()

        // 2. Valid SQLite database in rollback (DELETE) journal mode instead of WAL.
        try FileManager.default.removeItem(at: paths.catalogDBURL)
        let queue = try DatabaseQueue(path: paths.catalogDBURL.path)
        try queue.write { db in
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
            try db.execute(sql: "PRAGMA user_version = \(DatabaseManager.currentCatalogSchemaVersion)")
            try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY)")
        }
        try queue.close()

        #expect(!poolMgr.isCatalogReady)
        try poolMgr.withStores { _, _, catReady, _ in
            #expect(!catReady)
        }
        let roNonWAL = try DatabaseManager(paths: paths, readonly: true)
        #expect(!roNonWAL.isCatalogReady)
        try roNonWAL.closeAll()
    }
}

import Darwin
public import Foundation
import System

public struct StartupJanitorReport: Sendable, Equatable {
    public let purgedSessionDirs: Int
    public let skippedLiveSessionDirs: Int
    public let purgedExpiredPlans: Int
    public let purgedStaleTempFiles: Int
    public let ranWALTruncateCheckpoint: Bool
    public let durationMS: Int

    public init(
        purgedSessionDirs: Int, skippedLiveSessionDirs: Int, purgedExpiredPlans: Int,
        purgedStaleTempFiles: Int, ranWALTruncateCheckpoint: Bool, durationMS: Int
    ) {
        self.purgedSessionDirs = purgedSessionDirs
        self.skippedLiveSessionDirs = skippedLiveSessionDirs
        self.purgedExpiredPlans = purgedExpiredPlans
        self.purgedStaleTempFiles = purgedStaleTempFiles
        self.ranWALTruncateCheckpoint = ranWALTruncateCheckpoint
        self.durationMS = durationMS
    }
}

/// Safe startup maintenance janitor scoped strictly to CmdRack-managed directories (zero TCC paths).
/// - Probes `pty-sessions/*/session.lock` with non-blocking `O_EXLOCK | O_NONBLOCK | O_NOFOLLOW`
///   to purge orphaned dead session directories while skipping live locked ones.
/// - Purges expired `plans/*.json` files.
/// - Purges `> 1 h` `.cmdrack.tmp.*` and `.cmdrack.link.*` leftovers without following symlinks.
/// - Conditionally runs idle `PRAGMA wal_checkpoint(TRUNCATE)` when WAL exceeds threshold.
public struct StartupJanitorUseCase: Sendable {
    public static let defaultStaleTempAgeSeconds: TimeInterval = 3_600
    public static let defaultWALTruncateThresholdBytes: Int64 = 4 * 1024 * 1024

    public let paths: AppPaths
    private let databaseManager: DatabaseManager?
    private let staleTempAgeSeconds: TimeInterval
    private let walTruncateThresholdBytes: Int64
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        databaseManager: DatabaseManager? = nil,
        staleTempAgeSeconds: TimeInterval = StartupJanitorUseCase.defaultStaleTempAgeSeconds,
        walTruncateThresholdBytes: Int64 = StartupJanitorUseCase.defaultWALTruncateThresholdBytes,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.databaseManager = databaseManager
        self.staleTempAgeSeconds = max(0, staleTempAgeSeconds)
        self.walTruncateThresholdBytes = max(0, walTruncateThresholdBytes)
        self.nowProvider = nowProvider
    }

    public func run(isIdle: Bool = true, forceWALCheckpoint: Bool = false) throws(RackError) -> StartupJanitorReport {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let now = nowProvider()

        let (purgedSessions, skippedLiveSessions) = cleanOrphanedPTYSessions(now: now)
        let purgedPlans = cleanExpiredPlans(now: now)
        let purgedTempFiles = cleanStaleTempArtifacts(now: now)

        var ranCheckpoint = false
        if isIdle, let databaseManager, !databaseManager.isReadOnly,
            forceWALCheckpoint || shouldCheckpointWAL()
        {
            try databaseManager.checkpointWALTruncate()
            ranCheckpoint = true
        }

        let elapsed = startedAt.duration(to: clock.now)
        let durationMS = max(
            0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
        return StartupJanitorReport(
            purgedSessionDirs: purgedSessions,
            skippedLiveSessionDirs: skippedLiveSessions,
            purgedExpiredPlans: purgedPlans,
            purgedStaleTempFiles: purgedTempFiles,
            ranWALTruncateCheckpoint: ranCheckpoint,
            durationMS: durationMS
        )
    }

    // MARK: - Private Cleanup Phases

    private func cleanOrphanedPTYSessions(now: Date) -> (purged: Int, skippedLive: Int) {
        let root = paths.ptySessionsDirURL
        let rootStatus = UnsafeDarwinBridge.inspectPath(root.path)
        guard rootStatus.exists, !rootStatus.isSymlink,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: []
            )
        else { return (0, 0) }

        var purged = 0
        var skippedLive = 0
        for entry in entries {
            let status = UnsafeDarwinBridge.inspectPath(entry.path)
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard status.exists, !status.isSymlink, isDir else { continue }
            let lockURL = entry.appendingPathComponent("session.lock", isDirectory: false)
            let lockStatus = UnsafeDarwinBridge.inspectPath(lockURL.path)
            if lockStatus.exists && lockStatus.isSymlink {
                skippedLive += 1
                continue
            }
            if !lockStatus.exists {
                if isOlderThanThreshold(atPath: entry.path, now: now) {
                    if (try? FileManager.default.removeItem(at: entry)) != nil { purged += 1 }
                } else {
                    skippedLive += 1
                }
                continue
            }
            switch probeExclusiveNonBlockingLockAndPurge(at: lockURL, entryURL: entry) {
            case .purged:
                purged += 1
            case .heldByLiveProcess:
                skippedLive += 1
            }
        }
        return (purged, skippedLive)
    }

    private enum LockProbeResult {
        case purged
        case heldByLiveProcess
    }

    private func probeExclusiveNonBlockingLockAndPurge(at lockURL: URL, entryURL: URL) -> LockProbeResult {
        let options: FileDescriptor.OpenOptions = [
            .nonBlocking,
            .noFollow,
            .closeOnExec,
            FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK),
        ]
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                FilePath(lockURL.path), .readWrite, options: options, retryOnInterrupt: true)
        } catch {
            return .heldByLiveProcess
        }
        defer { try? fd.close() }
        if (try? FileManager.default.removeItem(at: entryURL)) != nil {
            return .purged
        }
        return .heldByLiveProcess
    }

    private func cleanExpiredPlans(now: Date) -> Int {
        let root = paths.plansDirURL
        let rootStatus = UnsafeDarwinBridge.inspectPath(root.path)
        guard rootStatus.exists, !rootStatus.isSymlink else { return 0 }
        let lockURL = root.appendingPathComponent(".plans.lock", isDirectory: false)
        let purgedCount = try? AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) -> Int in
            guard
                let entries = try? FileManager.default.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: nil, options: []
                )
            else { return 0 }
            let decoder = ActionPlan.makeJSONDecoder()
            var purged = 0
            for entry in entries where entry.pathExtension.lowercased() == "json" {
                let status = UnsafeDarwinBridge.inspectPath(entry.path)
                guard status.exists, !status.isSymlink else { continue }
                guard let data = try? Data(contentsOf: entry),
                    let plan = try? decoder.decode(ActionPlan.self, from: data)
                else { continue }
                if plan.isExpired(at: now) {
                    if (try? FileManager.default.removeItem(at: entry)) != nil { purged += 1 }
                }
            }
            return purged
        }
        return purgedCount ?? 0
    }

    private func cleanStaleTempArtifacts(now: Date) -> Int {
        let roots = [
            paths.appSupportDirURL,
            paths.cachesDirURL,
            paths.logsDirURL,
            paths.plansDirURL,
            paths.backupsDirURL,
            paths.managedShellDirURL,
        ]
        var purged = 0
        var seenDirs: Set<String> = []
        for root in roots {
            let canonical = root.standardizedFileURL.path
            guard seenDirs.insert(canonical).inserted else { continue }
            let rootStatus = UnsafeDarwinBridge.inspectPath(root.path)
            guard rootStatus.exists, !rootStatus.isSymlink,
                let entries = try? FileManager.default.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: nil, options: []
                )
            else { continue }
            for entry in entries {
                let name = entry.lastPathComponent
                let isTmp = name.contains(".cmdrack.tmp.")
                let isLink = name.contains(".cmdrack.link.")
                guard isTmp || isLink else { continue }
                let status = UnsafeDarwinBridge.inspectPath(entry.path)
                if isTmp && status.isSymlink { continue }
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir && !status.isSymlink { continue }
                guard isOlderThanThreshold(atPath: entry.path, now: now) else { continue }
                if (try? FileManager.default.removeItem(at: entry)) != nil { purged += 1 }
            }
        }
        return purged
    }

    private func isOlderThanThreshold(atPath path: String, now: Date) -> Bool {
        guard let fp = UnsafeDarwinBridge.fileFingerprint(path) else { return false }
        let mtime = Date(timeIntervalSince1970: Double(fp.mtimeNS) / 1_000_000_000.0)
        return now.timeIntervalSince(mtime) >= staleTempAgeSeconds
    }

    private func shouldCheckpointWAL() -> Bool {
        let stateWAL = paths.stateDBURL.path + "-wal"
        let catalogWAL = paths.catalogDBURL.path + "-wal"
        let stateSize = Int64(UnsafeDarwinBridge.fileFingerprint(stateWAL)?.size ?? 0)
        let catalogSize = Int64(UnsafeDarwinBridge.fileFingerprint(catalogWAL)?.size ?? 0)
        return stateSize >= walTruncateThresholdBytes || catalogSize >= walTruncateThresholdBytes
    }
}

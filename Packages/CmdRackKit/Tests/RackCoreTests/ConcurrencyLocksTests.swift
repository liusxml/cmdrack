import Foundation
import RackCore
import Synchronization
import System
import Testing

@Suite("ConcurrencyLocks")
struct ConcurrencyLocksTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("PathSyncLockTable serializes concurrent mutations across canonical symlink aliases")
    func pathSyncLockContention() async throws {
        let dir = try makeTempDir(prefix: "synclock")
        let aliasDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-synclock-alias-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: aliasDir, withDestinationURL: dir)
        defer {
            try? FileManager.default.removeItem(at: aliasDir)
            try? FileManager.default.removeItem(at: dir)
        }

        let targetURL = dir.appendingPathComponent("config.env")
        let aliasURL = aliasDir.appendingPathComponent("config.env")
        let lockTable = PathSyncLockTable()
        let counter = Mutex<Int>(0)

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                let url = index.isMultiple(of: 2) ? targetURL : aliasURL
                group.addTask {
                    for _ in 0..<50 {
                        lockTable.withLock(for: url) {
                            counter.withLock { $0 += 1 }
                        }
                    }
                }
            }
        }
        #expect(counter.withLock { $0 } == 24 * 50)
    }

    @Test("PathAsyncFIFOSerializer enforces strict FIFO ordering and releases after throw")
    func pathAsyncFIFOStrictOrder() async {
        let table = PathAsyncFIFOSerializerTable()
        let keyURL = URL(fileURLWithPath: "/tmp/cmdrack-fifo-\(UUID().uuidString)")

        let order = Mutex<[Int]>([])
        let gate = AsyncGate()
        let started1 = AsyncGate()

        let task1 = Task {
            try? await table.withLock(for: keyURL) { () async throws(RackError) in
                order.withLock { $0.append(1) }
                await started1.open()
                await gate.wait()
                throw .ioError(path: keyURL.path, detail: "intentional failure")
            }
        }

        await started1.wait()

        // Enqueue waiters strictly in order 2 -> 3 -> 4 by yielding between spawns.
        let waiter2Entered = AsyncGate()
        let task2 = Task {
            await waiter2Entered.open()
            await table.withLock(for: keyURL) {
                order.withLock { $0.append(2) }
            }
        }
        await waiter2Entered.wait()
        try? await Task.sleep(for: .milliseconds(30))

        let waiter3Entered = AsyncGate()
        let task3 = Task {
            await waiter3Entered.open()
            await table.withLock(for: keyURL) {
                order.withLock { $0.append(3) }
            }
        }
        await waiter3Entered.wait()
        try? await Task.sleep(for: .milliseconds(30))

        let waiter4Entered = AsyncGate()
        let task4 = Task {
            await waiter4Entered.open()
            await table.withLock(for: keyURL) {
                order.withLock { $0.append(4) }
            }
        }
        await waiter4Entered.wait()
        try? await Task.sleep(for: .milliseconds(30))

        await gate.open()
        await task1.value
        await task2.value
        await task3.value
        await task4.value

        #expect(order.withLock { $0 } == [1, 2, 3, 4])
    }

    @Test("AdvisoryFileLock serializes exclusive access, probes held/free/missing, and rejects symlinks")
    func advisoryFileLockProbeAndELOOP() throws {
        let dir = try makeTempDir(prefix: "advlock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingLock = dir.appendingPathComponent("missing.lock")
        #expect(AdvisoryFileLock.probeExternalLock(at: missingLock) == false)
        // Probing a missing lock file must never create it.
        #expect(FileManager.default.fileExists(atPath: missingLock.path) == false)

        let lockURL = dir.appendingPathComponent("jq.formula.lock")
        try AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) in
            // Held exclusive lock reports true via non-blocking O_SHLOCK probe.
            #expect(AdvisoryFileLock.probeExternalLock(at: lockURL) == true)
        }
        // Released lock reports false and remains present without blocking.
        #expect(AdvisoryFileLock.probeExternalLock(at: lockURL) == false)

        let decoy = dir.appendingPathComponent("decoy")
        try Data("x".utf8).write(to: decoy)
        let symlinkLock = dir.appendingPathComponent("symlink.lock")
        try FileManager.default.createSymbolicLink(at: symlinkLock, withDestinationURL: decoy)

        var caughtSymlink = false
        do throws(RackError) {
            _ = try AdvisoryFileLock.withExclusiveLock(at: symlinkLock) { () throws(RackError) in
                Issue.record("Must not enter critical section for symlink lock path")
            }
        } catch {
            if case .configSymlinkDetected = error {
                caughtSymlink = true
            }
        }
        #expect(caughtSymlink == true)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

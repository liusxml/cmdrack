import Darwin
public import Foundation
import Synchronization
import System

internal func canonicalLockPathKey(for url: URL) -> String {
    let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    return parent.appendingPathComponent(url.lastPathComponent, isDirectory: false).path
}

/// Process-wide or scoped per-canonical-path synchronous lock table backed by `Synchronization.Mutex`.
/// Use strictly for short, non-`async` critical sections without suspension points.
public final class PathSyncLockTable: Sendable {
    public static let shared = PathSyncLockTable()

    private final class EntryLock: Sendable {
        let mutex = Mutex<Void>(())
    }

    private let locks = Mutex<[String: EntryLock]>([:])

    public init() {}

    public func withLock<T, E: Error>(for url: URL, body: () throws(E) -> T) throws(E) -> T {
        let entry = lockEntry(for: url)
        return try entry.mutex.withLock { _ throws(E) in
            try body()
        }
    }

    private func lockEntry(for url: URL) -> EntryLock {
        let key = canonicalLockPathKey(for: url)
        return locks.withLock { table in
            if let existing = table[key] {
                return existing
            }
            let created = EntryLock()
            table[key] = created
            return created
        }
    }
}

/// Strict FIFO async mutex backed by an `actor` waiter queue.
/// Hands ownership directly to the next queued waiter so newly arriving callers cannot barge in
/// across `await` suspension points (Swift actor-reentrancy-safe).
public actor PathAsyncFIFOSerializer {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public nonisolated func withLock<T: Sendable, E: Error>(
        _ operation: @Sendable () async throws(E) -> T
    ) async throws(E) -> T {
        await acquire()
        do throws(E) {
            let value = try await operation()
            await release()
            return value
        } catch {
            await release()
            throw error
        }
    }

    private func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

/// Per-canonical-path table of `PathAsyncFIFOSerializer` instances.
public final class PathAsyncFIFOSerializerTable: Sendable {
    public static let shared = PathAsyncFIFOSerializerTable()

    private let serializers = Mutex<[String: PathAsyncFIFOSerializer]>([:])

    public init() {}

    public func serializer(for url: URL) -> PathAsyncFIFOSerializer {
        let key = canonicalLockPathKey(for: url)
        return serializers.withLock { table in
            if let existing = table[key] {
                return existing
            }
            let created = PathAsyncFIFOSerializer()
            table[key] = created
            return created
        }
    }

    public func withLock<T: Sendable, E: Error>(
        for url: URL,
        operation: @Sendable () async throws(E) -> T
    ) async throws(E) -> T {
        try await serializer(for: url).withLock(operation)
    }
}

/// Cross-process BSD advisory file lock helpers using `System.FileDescriptor` (zero `unsafe`).
public enum AdvisoryFileLock: Sendable {
    /// Opens or creates `lockURL` (`0o600`) with `O_EXLOCK | O_NOFOLLOW | O_CLOEXEC`, executes `body`,
    /// and releases the lock on exit. Maps `ELOOP` to `RackError.configSymlinkDetected`.
    public static func withExclusiveLock<T>(
        at lockURL: URL,
        _ body: () throws(RackError) -> T
    ) throws(RackError) -> T {
        let fd: FileDescriptor
        do {
            let options: FileDescriptor.OpenOptions = [
                .create,
                .noFollow,
                .closeOnExec,
                FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK),
            ]
            fd = try FileDescriptor.open(
                FilePath(lockURL.path),
                .readWrite,
                options: options,
                permissions: [.ownerReadWrite],
                retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: lockURL.path)) ?? ""
            throw .configSymlinkDetected(path: lockURL.path, target: target)
        } catch {
            throw .ioError(path: lockURL.path, detail: error.localizedDescription)
        }

        defer {
            try? fd.close()
        }

        return try body()
    }

    /// Non-blocking probe for whether an external process currently holds an exclusive BSD lock on `lockURL`.
    /// Opens read-only with `O_NONBLOCK | O_SHLOCK | O_NOFOLLOW | O_CLOEXEC` and closes immediately if acquired.
    /// Never creates or mutates `lockURL`. Returns `false` for missing (`ENOENT`) or unlocked files.
    public static func probeExternalLock(at lockURL: URL) -> Bool {
        let options: FileDescriptor.OpenOptions = [
            .nonBlocking,
            .noFollow,
            .closeOnExec,
            FileDescriptor.OpenOptions(rawValue: Darwin.O_SHLOCK),
        ]
        do {
            let fd = try FileDescriptor.open(
                FilePath(lockURL.path),
                .readOnly,
                options: options,
                retryOnInterrupt: true
            )
            try? fd.close()
            return false
        } catch let errno as Errno {
            if errno.rawValue == Darwin.EWOULDBLOCK || errno.rawValue == Darwin.EAGAIN {
                return true
            }
            return false
        } catch {
            return false
        }
    }
}

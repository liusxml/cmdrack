import CFNetwork
import CoreServices
import Darwin
public import Foundation
import GRDB
import MachO
import SQLite3
import Security
import Synchronization
public import System

/// L1 system interop boundary.
/// This is the sole file in `RackCore` permitted to contain SE-0458 `unsafe` annotations,
/// C pointer interop, and `Unmanaged` bridging. All public APIs expose pure `Sendable` Swift types.
public enum UnsafeDarwinBridge: Sendable {
    public struct SymlinkStatus: Sendable, Equatable {
        public let exists: Bool
        public let isSymlink: Bool
        public let ownerUID: UInt32?
        public let permissions: UInt16?
        public let inode: UInt64?
        public let deviceID: UInt64?

        public init(
            exists: Bool,
            isSymlink: Bool,
            ownerUID: UInt32?,
            permissions: UInt16? = nil,
            inode: UInt64? = nil,
            deviceID: UInt64? = nil
        ) {
            self.exists = exists
            self.isSymlink = isSymlink
            self.ownerUID = ownerUID
            self.permissions = permissions
            self.inode = inode
            self.deviceID = deviceID
        }
    }

    public struct SystemProxyEndpoint: Sendable, Equatable {
        public let host: String
        public let port: Int

        public init(host: String, port: Int) {
            self.host = host
            self.port = port
        }

        /// Formats the endpoint as a proxy URL string with the given scheme,
        /// wrapping IPv6 literal hosts in brackets when needed.
        public func urlString(scheme: String) -> String {
            let formattedHost: String
            if host.contains(":"), !host.hasPrefix("["), !host.hasSuffix("]") {
                formattedHost = "[\(host)]"
            } else {
                formattedHost = host
            }
            return "\(scheme)://\(formattedHost):\(port)"
        }
    }

    public struct SystemProxySettings: Sendable, Equatable {
        public let http: SystemProxyEndpoint?
        public let https: SystemProxyEndpoint?
        public let socks: SystemProxyEndpoint?
        public let exceptionsList: [String]
        public let excludeSimpleHostnames: Bool

        public init(
            http: SystemProxyEndpoint?,
            https: SystemProxyEndpoint?,
            socks: SystemProxyEndpoint?,
            exceptionsList: [String],
            excludeSimpleHostnames: Bool
        ) {
            self.http = http
            self.https = https
            self.socks = socks
            self.exceptionsList = exceptionsList
            self.excludeSimpleHostnames = excludeSimpleHostnames
        }

        public var hasAnyProxy: Bool {
            http != nil || https != nil || socks != nil
        }
    }

    public struct FileFingerprint: Sendable, Equatable {
        public let deviceID: UInt64
        public let inode: UInt64
        public let mtimeNS: Int64
        public let size: UInt64

        public init(deviceID: UInt64, inode: UInt64, mtimeNS: Int64, size: UInt64) {
            self.deviceID = deviceID
            self.inode = inode
            self.mtimeNS = mtimeNS
            self.size = size
        }
    }

    public struct MountedVolumeInfo: Sendable, Equatable {
        public let mountPoint: String
        public let isOnRootVolume: Bool
        public let availableBytes: UInt64

        public init(mountPoint: String, isOnRootVolume: Bool, availableBytes: UInt64) {
            self.mountPoint = mountPoint
            self.isOnRootVolume = isOnRootVolume
            self.availableBytes = availableBytes
        }
    }

    public struct FSEventRecord: Sendable, Equatable {
        public let path: String
        public let flags: UInt32
        public let mustScanSubDirs: Bool

        public init(path: String, flags: UInt32, mustScanSubDirs: Bool) {
            self.path = path
            self.flags = flags
            self.mustScanSubDirs = mustScanSubDirs
        }
    }

    // MARK: - DarwinFileStat & Atomic Secure File Operations

    /// Returns the real user ID of the current process.
    public static func currentUserID() -> UInt32 {
        Darwin.getuid()
    }

    /// Returns a fast `lstat(2)` fingerprint (`deviceID`, `inode`, `mtimeNS`, `size`) without following symlinks.
    public static func fileFingerprint(_ path: String) -> FileFingerprint? {
        var st = Darwin.stat()
        guard unsafe Darwin.lstat(path, &st) == 0 else {
            return nil
        }
        let mtimeNS = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        return FileFingerprint(
            deviceID: UInt64(UInt32(bitPattern: st.st_dev)),
            inode: UInt64(st.st_ino),
            mtimeNS: mtimeNS,
            size: st.st_size >= 0 ? UInt64(st.st_size) : 0
        )
    }

    /// Inspects a filesystem path using `lstat(2)` without following symbolic links.
    public static func inspectPath(_ path: String) -> SymlinkStatus {
        var st = Darwin.stat()
        let rc = unsafe Darwin.lstat(path, &st)
        guard rc == 0 else {
            return SymlinkStatus(
                exists: false,
                isSymlink: false,
                ownerUID: nil,
                permissions: nil,
                inode: nil,
                deviceID: nil
            )
        }
        return makeSymlinkStatus(from: st)
    }

    /// Inspects a filesystem path using `lstat(2)` without following symbolic links, treating only
    /// `ENOENT` and `ENOTDIR` as absent (`exists == false`) and throwing `RackError.ioError` on
    /// permission or traversal errors such as `EACCES` / `ELOOP`.
    public static func inspectPathStrict(_ path: String) throws(RackError) -> SymlinkStatus {
        var st = Darwin.stat()
        let rc = unsafe Darwin.lstat(path, &st)
        if rc == 0 {
            return makeSymlinkStatus(from: st)
        }
        let err = Darwin.errno
        if err == Darwin.ENOENT || err == Darwin.ENOTDIR {
            return SymlinkStatus(
                exists: false,
                isSymlink: false,
                ownerUID: nil,
                permissions: nil,
                inode: nil,
                deviceID: nil
            )
        }
        throw .ioError(path: path, detail: posixErrorMessage(err))
    }

    private static func makeSymlinkStatus(from st: Darwin.stat) -> SymlinkStatus {
        let isLink = (st.st_mode & Darwin.S_IFMT) == Darwin.S_IFLNK
        let modeBits = UInt16(st.st_mode & 0o7777)
        return SymlinkStatus(
            exists: true,
            isSymlink: isLink,
            ownerUID: st.st_uid,
            permissions: modeBits,
            inode: UInt64(st.st_ino),
            deviceID: UInt64(UInt32(bitPattern: st.st_dev))
        )
    }

    /// Reads the immediate target of a symbolic link using `readlink(2)`.
    public static func readSymlinkDestination(atPath path: String) throws(RackError) -> String {
        var bufferSize = Int(Darwin.PATH_MAX)
        for _ in 0..<4 {
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let length = buffer.withUnsafeMutableBufferPointer { ptr in
                unsafe Darwin.readlink(path, ptr.baseAddress, ptr.count - 1)
            }
            if length < 0 {
                throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
            }
            if length < bufferSize - 1 {
                buffer[length] = 0
                let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            bufferSize *= 2
        }
        throw .ioError(path: path, detail: "Symbolic link target exceeds maximum supported length.")
    }

    /// Sets POSIX permissions (e.g. `0o600`) on an existing file, returning `0` on success or `-1` on failure.
    @discardableResult
    public static func setPermissions(_ mode: UInt16, atPath path: String) -> Int32 {
        unsafe Darwin.chmod(path, mode_t(mode))
    }

    /// Sets POSIX permissions (e.g. `0o600`) on an existing path, throwing `RackError.ioError` on failure.
    public static func setPermissionsOrThrow(_ mode: UInt16, atPath path: String) throws(RackError) {
        let rc = unsafe Darwin.chmod(path, mode_t(mode))
        if rc != 0 {
            throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
        }
    }

    /// Atomically writes `contents` to `path` via an exclusive temporary file in the same directory
    /// created with `O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW`, explicit `fchmod`, optional `fsync`,
    /// and atomic `rename(2)`.
    public static func createSecureFileAtomically(
        atPath path: String,
        permissions: UInt16 = 0o600,
        contents: Data,
        fsyncBeforeRename: Bool = true
    ) throws(RackError) {
        let targetURL = URL(fileURLWithPath: path)
        let directoryURL = targetURL.deletingLastPathComponent()
        let tempName = ".cmdrack.tmp.\(UUID().uuidString)"
        let tempPath = directoryURL.appendingPathComponent(tempName).path

        let fd = unsafe Darwin.open(
            tempPath,
            Darwin.O_CREAT | Darwin.O_EXCL | Darwin.O_WRONLY | Darwin.O_NOFOLLOW | Darwin.O_CLOEXEC,
            mode_t(permissions)
        )
        guard fd >= 0 else {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        var fdClosed = false
        var renamed = false
        defer {
            if !fdClosed {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = unsafe Darwin.unlink(tempPath)
            }
        }

        if Darwin.fchmod(fd, mode_t(permissions)) != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        try writeAllBytes(contents, to: fd, pathForError: tempPath)

        if fsyncBeforeRename, Darwin.fsync(fd) != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        let closeRC = Darwin.close(fd)
        fdClosed = true
        if closeRC != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        if unsafe Darwin.rename(tempPath, path) != 0 {
            throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
        }
        renamed = true
    }

    public struct SymlinkIdentity: Sendable, Equatable {
        public let inode: UInt64
        public let deviceID: UInt64?
        public let destination: String

        public init(inode: UInt64, deviceID: UInt64?, destination: String) {
            self.inode = inode
            self.deviceID = deviceID
            self.destination = destination
        }
    }

    public enum SymlinkPlacementStatus: Sendable, Equatable {
        case installed
        case permissionDenied
        case conflictExists
        case failed(String)
    }

    /// Atomically creates a brand-new secure file inside `directoryURL`, starting with `preferredFilename`
    /// and retrying with a UUID suffix on `EEXIST` via `renamex_np(..., RENAME_EXCL)` so concurrent backups
    /// can never clobber one another or return duplicate URLs.
    public static func createUniqueSecureFileAtomically(
        inDirectory directoryURL: URL,
        preferredFilename: String,
        permissions: UInt16 = 0o600,
        contents: Data,
        fsyncBeforeRename: Bool = true
    ) throws(RackError) -> URL {
        let tempName = ".cmdrack.tmp.\(UUID().uuidString)"
        let tempPath = directoryURL.appendingPathComponent(tempName).path

        let fd = unsafe Darwin.open(
            tempPath,
            Darwin.O_CREAT | Darwin.O_EXCL | Darwin.O_WRONLY | Darwin.O_NOFOLLOW | Darwin.O_CLOEXEC,
            mode_t(permissions)
        )
        guard fd >= 0 else {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        var fdClosed = false
        var renamed = false
        defer {
            if !fdClosed {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = unsafe Darwin.unlink(tempPath)
            }
        }

        if Darwin.fchmod(fd, mode_t(permissions)) != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }
        try writeAllBytes(contents, to: fd, pathForError: tempPath)
        if fsyncBeforeRename, Darwin.fsync(fd) != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        let closeRC = Darwin.close(fd)
        fdClosed = true
        if closeRC != 0 {
            throw .ioError(path: tempPath, detail: posixErrorMessage(Darwin.errno))
        }

        for attempt in 0..<32 {
            let candidateName =
                attempt == 0
                ? preferredFilename
                : "\(preferredFilename).\(UUID().uuidString.prefix(8))"
            let candidateURL = directoryURL.appendingPathComponent(candidateName, isDirectory: false)
            if unsafe Darwin.renamex_np(tempPath, candidateURL.path, UInt32(Darwin.RENAME_EXCL)) == 0 {
                renamed = true
                return candidateURL
            }
            let err = Darwin.errno
            if err == Darwin.EEXIST {
                continue
            }
            throw .ioError(path: candidateURL.path, detail: posixErrorMessage(err))
        }

        throw .ioError(
            path: directoryURL.path, detail: "Failed to allocate a unique backup filename after 32 attempts.")
    }

    /// Removes a symbolic link via non-recursive `unlink(2)` only after re-verifying `lstat(2)`
    /// (`isSymlink`, `inode`, `deviceID`) and `readlink(2)` match `expected`.
    /// Never follows symlinks and never deletes regular files or directories.
    public static func unlinkSymlinkIfMatching(
        atPath path: String,
        expected: SymlinkIdentity
    ) throws(RackError) -> Bool {
        let live = try inspectPathStrict(path)
        guard live.exists else {
            return false
        }
        guard
            live.isSymlink,
            live.inode == expected.inode,
            expected.deviceID == nil || live.deviceID == expected.deviceID
        else {
            throw .ioError(path: path, detail: "Path identity changed before symlink removal.")
        }
        let liveDestination = try readSymlinkDestination(atPath: path)
        guard liveDestination == expected.destination else {
            throw .ioError(path: path, detail: "Symlink destination changed before removal.")
        }

        if unsafe Darwin.unlink(path) == 0 {
            return true
        }
        let err = Darwin.errno
        if err == Darwin.ENOENT {
            return false
        }
        throw .ioError(path: path, detail: posixErrorMessage(err))
    }

    /// Atomically creates or replaces a symbolic link at `path` pointing to `destinationPath` without
    /// using recursive deletion.
    /// - When `replacing` is `nil`, uses `renamex_np(..., RENAME_EXCL)` so a concurrently created file is never overwritten.
    /// - When `replacing` is provided, re-verifies `lstat(2)` + `readlink(2)` match `replacing` before atomic `rename(2)`.
    public static func placeSymlinkAtomically(
        atPath path: String,
        destinationPath: String,
        replacing expected: SymlinkIdentity?
    ) -> SymlinkPlacementStatus {
        let targetURL = URL(fileURLWithPath: path)
        let parentURL = targetURL.deletingLastPathComponent()
        let tempPath = parentURL.appendingPathComponent(".cmdrack.link.\(UUID().uuidString)").path

        if unsafe Darwin.symlink(destinationPath, tempPath) != 0 {
            return classifyPosixSymlinkError(Darwin.errno)
        }

        var installed = false
        defer {
            if !installed {
                _ = unsafe Darwin.unlink(tempPath)
            }
        }

        if let expected {
            let live = inspectPath(path)
            guard
                live.exists,
                live.isSymlink,
                live.inode == expected.inode,
                expected.deviceID == nil || live.deviceID == expected.deviceID,
                let liveDest = try? readSymlinkDestination(atPath: path),
                liveDest == expected.destination
            else {
                return .conflictExists
            }
            if unsafe Darwin.rename(tempPath, path) == 0 {
                installed = true
                return .installed
            }
            return classifyPosixSymlinkError(Darwin.errno)
        }

        if unsafe Darwin.renamex_np(tempPath, path, UInt32(Darwin.RENAME_EXCL)) == 0 {
            installed = true
            return .installed
        }
        let err = Darwin.errno
        if err == Darwin.EEXIST {
            return .conflictExists
        }
        return classifyPosixSymlinkError(err)
    }

    private static func classifyPosixSymlinkError(_ err: Int32) -> SymlinkPlacementStatus {
        if err == Darwin.EACCES || err == Darwin.EPERM || err == Darwin.EROFS {
            return .permissionDenied
        }
        return .failed(posixErrorMessage(err))
    }

    /// Appends `data` to `path` using `O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW`.
    /// Intended for single-line `< 4 KB` append-only audit logs such as `mcp.jsonl`.
    public static func appendBytesAtomically(
        _ data: Data,
        toPath path: String,
        permissions: UInt16 = 0o600
    ) throws(RackError) {
        guard !data.isEmpty else { return }

        let fd = unsafe Darwin.open(
            path,
            Darwin.O_WRONLY | Darwin.O_CREAT | Darwin.O_APPEND | Darwin.O_NOFOLLOW | Darwin.O_CLOEXEC,
            mode_t(permissions)
        )
        guard fd >= 0 else {
            throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
        }

        var fdClosed = false
        defer {
            if !fdClosed {
                _ = Darwin.close(fd)
            }
        }

        try writeAllBytes(data, to: fd, pathForError: path)

        let closeRC = Darwin.close(fd)
        fdClosed = true
        if closeRC != 0 {
            throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
        }
    }

    // MARK: - DarwinStdioIsolator

    /// Physically isolates `STDOUT_FILENO` for JSON-RPC transports:
    /// flushes `stdout`, duplicates it via `F_DUPFD_CLOEXEC`, and redirects `STDOUT_FILENO` to `STDERR_FILENO`.
    public static func isolateStandardOutput() throws(RackError) -> FileDescriptor {
        _ = unsafe Darwin.fflush(Darwin.stdout)
        return try isolateFileDescriptor(
            .standardOutput,
            redirectingTo: .standardError,
            minimumDuplicateRawValue: 3
        )
    }

    /// Duplicates `source` with `F_DUPFD_CLOEXEC` (at raw value `>= minimumDuplicateRawValue`)
    /// and redirects `source` to `target` via `dup2(2)`.
    public static func isolateFileDescriptor(
        _ source: FileDescriptor,
        redirectingTo target: FileDescriptor,
        minimumDuplicateRawValue: Int32 = 3
    ) throws(RackError) -> FileDescriptor {
        let duplicatedFD = Darwin.fcntl(source.rawValue, Darwin.F_DUPFD_CLOEXEC, minimumDuplicateRawValue)
        guard duplicatedFD >= 0 else {
            throw .ioError(path: "fd:\(source.rawValue)", detail: posixErrorMessage(Darwin.errno))
        }

        let dup2RC = Darwin.dup2(target.rawValue, source.rawValue)
        guard dup2RC >= 0 else {
            let savedErrno = Darwin.errno
            _ = Darwin.close(duplicatedFD)
            throw .ioError(path: "fd:\(source.rawValue)", detail: posixErrorMessage(savedErrno))
        }

        return FileDescriptor(rawValue: duplicatedFD)
    }

    /// Returns whether `FD_CLOEXEC` is enabled on the given file descriptor.
    public static func isCloseOnExecEnabled(for fileDescriptor: FileDescriptor) throws(RackError) -> Bool {
        let flags = Darwin.fcntl(fileDescriptor.rawValue, Darwin.F_GETFD)
        guard flags >= 0 else {
            throw .ioError(path: "fd:\(fileDescriptor.rawValue)", detail: posixErrorMessage(Darwin.errno))
        }
        return (flags & Darwin.FD_CLOEXEC) != 0
    }

    // MARK: - SQLitePersistWAL

    /// Enables `SQLITE_FCNTL_PERSIST_WAL` on a GRDB database connection so WAL files persist cleanly
    /// across read-only CLI/MCP clients. Kept `internal` so `GRDB` / `OpaquePointer` never leak into public API.
    internal static func enablePersistWAL(on database: Database) throws(RackError) {
        guard let connection = unsafe database.sqliteConnection else {
            throw .databaseError(detail: "SQLite connection is unavailable.")
        }
        var enableFlag: Int32 = 1
        let rc = unsafe sqlite3_file_control(connection, nil, SQLITE_FCNTL_PERSIST_WAL, &enableFlag)
        guard rc == SQLITE_OK else {
            throw .databaseError(detail: "Failed to enable SQLITE_FCNTL_PERSIST_WAL (code: \(rc)).")
        }
    }

    // MARK: - SystemProxyReader

    /// Reads the current macOS system-wide proxy configuration via `CFNetworkCopySystemProxySettings`.
    public static func readSystemProxySettings() -> SystemProxySettings? {
        guard let unmanaged = unsafe CFNetworkCopySystemProxySettings() else {
            return nil
        }
        let cfDict = unsafe unmanaged.takeRetainedValue()
        guard let rawDict = cfDict as? [String: Any] else {
            return nil
        }
        return parseSystemProxyDictionary(rawDict)
    }

    internal static func parseSystemProxyDictionary(_ rawDict: [String: Any]) -> SystemProxySettings? {
        let http = parseEndpoint(
            in: rawDict,
            enableKey: kCFNetworkProxiesHTTPEnable as String,
            hostKey: kCFNetworkProxiesHTTPProxy as String,
            portKey: kCFNetworkProxiesHTTPPort as String
        )
        let https = parseEndpoint(
            in: rawDict,
            enableKey: kCFNetworkProxiesHTTPSEnable as String,
            hostKey: kCFNetworkProxiesHTTPSProxy as String,
            portKey: kCFNetworkProxiesHTTPSPort as String
        )
        let socks = parseEndpoint(
            in: rawDict,
            enableKey: kCFNetworkProxiesSOCKSEnable as String,
            hostKey: kCFNetworkProxiesSOCKSProxy as String,
            portKey: kCFNetworkProxiesSOCKSPort as String
        )

        let exceptions =
            (rawDict[kCFNetworkProxiesExceptionsList as String] as? [String])?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        let excludeSimple = isEnabledNumber(rawDict[kCFNetworkProxiesExcludeSimpleHostnames as String])

        return SystemProxySettings(
            http: http,
            https: https,
            socks: socks,
            exceptionsList: exceptions,
            excludeSimpleHostnames: excludeSimple
        )
    }

    // MARK: - PTY Inspection

    /// Checks whether the given PTY file descriptor has terminal echo disabled (`!(c_lflag & ECHO)`).
    public static func isPTYEchoDisabled(fileDescriptor: Int32) -> Bool {
        var tty = Darwin.termios()
        guard unsafe Darwin.tcgetattr(fileDescriptor, &tty) == 0 else {
            return false
        }
        return (tty.c_lflag & tcflag_t(Darwin.ECHO)) == 0
    }

    // MARK: - FSEvents, RSAPSS-SHA512, dyld Shared Cache, and Bulk Disk Sizing

    /// Observes filesystem changes across `roots` using CoreServices `FSEvents` bound to a dedicated
    /// serial `DispatchQueue`. Paths are canonicalized with `resolvingSymlinksInPath()`.
    /// Stream termination dispatches `Stop -> Invalidate -> Release` onto that exact serial queue.
    public static func observeFileSystem(
        roots: [String],
        fileLevel: Bool,
        latency: TimeInterval
    ) -> AsyncStream<[FSEventRecord]> {
        var seen: Set<String> = []
        var canonicalRoots: [String] = []
        for rawRoot in roots {
            let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let canonical = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(canonical).inserted {
                canonicalRoots.append(canonical)
            }
        }
        guard !canonicalRoots.isEmpty else {
            return AsyncStream { continuation in
                continuation.finish()
            }
        }

        let clampedLatency = max(0, latency)
        return AsyncStream { continuation in
            let queue = DispatchQueue(label: "com.chonkybird.cmdrack.fsevents.\(UUID().uuidString)")
            let callbackBox = FSEventCallbackBox(continuation: continuation)
            let stateBox = unsafe FSEventStreamStateBox()

            var context = unsafe FSEventStreamContext(
                version: 0,
                info: unsafe Unmanaged.passUnretained(callbackBox).toOpaque(),
                retain: { pointer in
                    guard let pointer = unsafe pointer else { return nil }
                    let retained = unsafe Unmanaged<FSEventCallbackBox>.fromOpaque(pointer).retain()
                    return unsafe UnsafeRawPointer(retained.toOpaque())
                },
                release: { pointer in
                    guard let pointer = unsafe pointer else { return }
                    unsafe Unmanaged<FSEventCallbackBox>.fromOpaque(pointer).release()
                },
                copyDescription: nil
            )

            var createFlags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            )
            if fileLevel {
                createFlags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
            }

            let pathsCF = canonicalRoots as CFArray
            let callback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, _ in
                guard let info = unsafe info, eventCount > 0 else { return }
                let box = unsafe Unmanaged<FSEventCallbackBox>.fromOpaque(info).takeUnretainedValue()
                let pathsArray = unsafe Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
                guard let paths = pathsArray as? [String], paths.count >= eventCount else { return }

                let mustScanMask = UInt32(
                    kFSEventStreamEventFlagMustScanSubDirs
                        | kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped
                )
                var records: [FSEventRecord] = []
                records.reserveCapacity(eventCount)
                for index in 0..<eventCount {
                    let flag = unsafe eventFlags[index]
                    records.append(
                        FSEventRecord(
                            path: paths[index],
                            flags: flag,
                            mustScanSubDirs: (flag & mustScanMask) != 0
                        )
                    )
                }
                box.continuation.yield(records)
            }

            let callbackStarted = withExtendedLifetime(callbackBox) { () -> Bool in
                guard
                    let stream = unsafe FSEventStreamCreate(
                        kCFAllocatorDefault,
                        callback,
                        &context,
                        pathsCF,
                        FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                        clampedLatency,
                        createFlags
                    )
                else {
                    return false
                }

                unsafe FSEventStreamSetDispatchQueue(stream, queue)

                let handle = unsafe FSEventStreamHandle(raw: stream)
                let started = unsafe FSEventStreamStart(stream)
                guard started else {
                    queue.async {
                        unsafe FSEventStreamInvalidate(handle.raw)
                        unsafe FSEventStreamRelease(handle.raw)
                    }
                    return false
                }

                let alreadyTerminated = unsafe stateBox.install(handle)
                if alreadyTerminated {
                    queue.async {
                        unsafe FSEventStreamStop(handle.raw)
                        unsafe FSEventStreamInvalidate(handle.raw)
                        unsafe FSEventStreamRelease(handle.raw)
                    }
                    return true
                }

                continuation.onTermination = { _ in
                    guard let ownedHandle = unsafe stateBox.takeForTermination() else { return }
                    queue.async {
                        unsafe FSEventStreamStop(ownedHandle.raw)
                        unsafe FSEventStreamInvalidate(ownedHandle.raw)
                        unsafe FSEventStreamRelease(ownedHandle.raw)
                    }
                }
                return true
            }
            if !callbackStarted {
                continuation.finish()
            }
        }
    }

    /// Verifies an RSA-PSS SHA-512 signature (`PS512`) against a PEM-encoded RSA public key
    /// (supports X.509 SPKI `BEGIN PUBLIC KEY` and PKCS#1 `BEGIN RSA PUBLIC KEY`).
    public static func verifyRSAPSSSHA512Signature(
        publicKeyPEM: Data,
        signingInput: Data,
        signature: Data
    ) -> Bool {
        guard !publicKeyPEM.isEmpty, !signature.isEmpty,
            let derData = decodeRSAPublicKeyPEM(publicKeyPEM)
        else {
            return false
        }

        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        guard
            let publicKey = SecKeyCreateWithData(
                derData as CFData,
                attributes as CFDictionary,
                nil
            )
        else {
            return false
        }

        guard SecKeyIsAlgorithmSupported(publicKey, .verify, .rsaSignatureMessagePSSSHA512) else {
            return false
        }

        return SecKeyVerifySignature(
            publicKey,
            .rsaSignatureMessagePSSSHA512,
            signingInput as CFData,
            signature as CFData,
            nil
        )
    }

    /// Returns whether `path` resides in the macOS dyld shared cache.
    public static func dyldSharedCacheContains(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return path.withCString { cPath in
            unsafe _dyld_shared_cache_contains_path(cPath)
        }
    }

    /// Queries `fstatfs(2)` for `path`, returning pure-Swift volume mount & free-space info.
    public static func inspectMountedVolume(atPath path: String) -> MountedVolumeInfo? {
        guard !path.isEmpty else { return nil }
        let fd = unsafe Darwin.open(path, Darwin.O_EVTONLY | Darwin.O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var stats = Darwin.statfs()
        guard unsafe Darwin.fstatfs(fd, &stats) == 0 else { return nil }
        let mountPoint: String = withUnsafeBytes(of: stats.f_mntonname) { rawBuffer in
            let bytes = unsafe rawBuffer.prefix { $0 != 0 }
            return unsafe String(decoding: bytes, as: UTF8.self)
        }
        let availableBytes = UInt64(stats.f_bavail) &* UInt64(stats.f_bsize)
        return MountedVolumeInfo(
            mountPoint: mountPoint,
            isOnRootVolume: mountPoint == "/",
            availableBytes: availableBytes
        )
    }

    /// Returns `false` when a path under `/Volumes/<vol>` is unmounted or fell back onto `/`.
    public static func isExternalStoragePathOnline(_ path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if standardized.hasPrefix("/Volumes/") {
            let remainder = standardized.dropFirst("/Volumes/".count)
            guard let volumeName = remainder.split(separator: "/", maxSplits: 1).first, !volumeName.isEmpty else {
                return false
            }
            let volumeRoot = "/Volumes/\(volumeName)"
            guard let info = inspectMountedVolume(atPath: volumeRoot), !info.isOnRootVolume else {
                return false
            }
            return info.mountPoint == volumeRoot || info.mountPoint.hasPrefix("/Volumes/")
        }

        var cursor = URL(fileURLWithPath: standardized)
        while true {
            if inspectMountedVolume(atPath: cursor.path) != nil {
                return true
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                return false
            }
            cursor = parent
        }
    }

    /// Measures total allocated disk bytes under `path` via non-recursive DFS and `getattrlistbulk(2)`.
    /// Requests `ATTR_CMN_ERROR` (packed immediately after `ATTR_CMN_RETURNED_ATTRS` and before `ATTR_CMN_NAME`),
    /// skips per-entry errors and unreadable subdirectories, deduplicates `VREG` hardlinks (`linkCount > 1`)
    /// by `(devID, fileID)`, and never follows symbolic links.
    public static func measureDirectoryAllocatedBytes(atPath path: String) throws(RackError) -> UInt64 {
        var attrList = Darwin.attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FILEID)
        attrList.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        var buffer = [UInt64](repeating: 0, count: 8192)  // 64 KiB, 8-byte aligned
        // Path-only DFS stack keeps strictly 1 open directory FD at a time (no EMFILE on >256 subdirs).
        var stack: [String] = [path]
        var seenDirectories: Set<FileObjectKey> = []
        var seenHardlinks: Set<FileObjectKey> = []
        var totalAllocatedBytes: UInt64 = 0
        var isRoot = true

        while let currentPath = stack.popLast() {
            let fd = unsafe Darwin.open(
                currentPath,
                Darwin.O_RDONLY | Darwin.O_DIRECTORY | Darwin.O_NOFOLLOW | Darwin.O_CLOEXEC
            )
            guard fd >= 0 else {
                if isRoot {
                    throw .ioError(path: path, detail: posixErrorMessage(Darwin.errno))
                }
                continue
            }
            defer { _ = Darwin.close(fd) }

            if isRoot {
                isRoot = false
                var rootStat = Darwin.stat()
                if unsafe Darwin.fstat(fd, &rootStat) == 0 {
                    seenDirectories.insert(
                        FileObjectKey(
                            deviceID: UInt32(bitPattern: rootStat.st_dev),
                            fileID: UInt64(rootStat.st_ino)
                        )
                    )
                }
            }

            let scanResult = scanDirectoryBulk(
                fd: fd,
                directoryPath: currentPath,
                attrList: &attrList,
                buffer: &buffer,
                seenDirectories: &seenDirectories,
                seenHardlinks: &seenHardlinks
            )
            totalAllocatedBytes &+= scanResult.allocatedBytes
            stack.append(contentsOf: scanResult.subdirectories)
        }

        return totalAllocatedBytes
    }

    // MARK: - Private Helpers

    private struct FileObjectKey: Hashable {
        let deviceID: UInt32
        let fileID: UInt64
    }

    private struct BulkScanResult {
        var allocatedBytes: UInt64 = 0
        var subdirectories: [String] = []
    }

    private final class FSEventCallbackBox: Sendable {
        let continuation: AsyncStream<[FSEventRecord]>.Continuation

        init(continuation: AsyncStream<[FSEventRecord]>.Continuation) {
            self.continuation = continuation
        }
    }

    @unsafe private struct FSEventStreamHandle: @unchecked Sendable {
        let raw: FSEventStreamRef
    }

    @unsafe private final class FSEventStreamStateBox: Sendable {
        @unsafe private struct State: @unchecked Sendable {
            var handle: FSEventStreamHandle?
            var terminated = false
        }

        private let state = unsafe Mutex<State>(unsafe State())

        func install(_ handle: FSEventStreamHandle) -> Bool {
            unsafe state.withLock { current in
                if unsafe current.terminated {
                    return true
                }
                unsafe current.handle = handle
                return false
            }
        }

        func takeForTermination() -> FSEventStreamHandle? {
            unsafe state.withLock { current in
                unsafe current.terminated = true
                let handle = unsafe current.handle
                unsafe current.handle = nil
                return unsafe handle
            }
        }
    }

    private static func decodeRSAPublicKeyPEM(_ pemData: Data) -> Data? {
        guard let text = String(data: pemData, encoding: .utf8) else {
            return nil
        }
        let markerPairs = [
            ("-----BEGIN PUBLIC KEY-----", "-----END PUBLIC KEY-----"),
            ("-----BEGIN RSA PUBLIC KEY-----", "-----END RSA PUBLIC KEY-----"),
        ]
        for (beginMarker, endMarker) in markerPairs {
            guard let beginRange = text.range(of: beginMarker),
                let endRange = text.range(of: endMarker, range: beginRange.upperBound..<text.endIndex)
            else {
                continue
            }
            let body = text[beginRange.upperBound..<endRange.lowerBound]
            let stripped = body.filter { !$0.isWhitespace && !$0.isNewline }
            guard !stripped.isEmpty, let decoded = Data(base64Encoded: stripped), !decoded.isEmpty else {
                return nil
            }
            return decoded
        }
        return nil
    }

    private static func scanDirectoryBulk(
        fd: Int32,
        directoryPath: String,
        attrList: inout Darwin.attrlist,
        buffer: inout [UInt64],
        seenDirectories: inout Set<FileObjectKey>,
        seenHardlinks: inout Set<FileObjectKey>
    ) -> BulkScanResult {
        var result = BulkScanResult()
        let basePrefix = directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/"
        let byteCapacity = buffer.count * MemoryLayout<UInt64>.stride

        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int32 in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return unsafe Darwin.getattrlistbulk(fd, &attrList, base, rawBuffer.count, 0)
            }
            if count < 0 {
                let err = Darwin.errno
                if err == Darwin.EINTR {
                    continue
                }
                break
            }
            if count == 0 {
                break
            }

            buffer.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                let bufferEnd = min(rawBuffer.count, byteCapacity)
                var entryStart = 0

                for _ in 0..<Int(count) {
                    guard entryStart + MemoryLayout<UInt32>.size <= bufferEnd else { break }
                    let recordLength = Int(unsafe base.loadUnaligned(fromByteOffset: entryStart, as: UInt32.self))
                    guard recordLength >= MemoryLayout<UInt32>.size + MemoryLayout<Darwin.attribute_set_t>.size,
                        entryStart + recordLength <= bufferEnd
                    else {
                        break
                    }
                    let entryEnd = entryStart + recordLength
                    defer { entryStart = entryEnd }

                    var cursor = entryStart + MemoryLayout<UInt32>.size
                    let returned = unsafe base.loadUnaligned(
                        fromByteOffset: cursor,
                        as: Darwin.attribute_set_t.self
                    )
                    cursor += MemoryLayout<Darwin.attribute_set_t>.size

                    // Per `man 2 getattrlistbulk`, ATTR_CMN_ERROR is packed immediately after
                    // ATTR_CMN_RETURNED_ATTRS and before ATTR_CMN_NAME.
                    var entryError: UInt32 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                        guard cursor + MemoryLayout<UInt32>.size <= entryEnd else { continue }
                        entryError = unsafe base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                        cursor += MemoryLayout<UInt32>.size
                    }
                    if entryError != 0 {
                        continue
                    }

                    var entryName: String?
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                        let nameRefOffset = cursor
                        guard cursor + MemoryLayout<Darwin.attrreference_t>.size <= entryEnd else { continue }
                        let nameRef = unsafe base.loadUnaligned(
                            fromByteOffset: cursor,
                            as: Darwin.attrreference_t.self
                        )
                        cursor += MemoryLayout<Darwin.attrreference_t>.size
                        let nameStart = nameRefOffset + Int(nameRef.attr_dataoffset)
                        let nameLen = Int(nameRef.attr_length)
                        guard nameStart >= entryStart, nameLen >= 0, nameStart + nameLen <= entryEnd else {
                            continue
                        }
                        let rawSlice = unsafe UnsafeRawBufferPointer(
                            rebasing: rawBuffer[nameStart..<(nameStart + nameLen)]
                        )
                        var trimmedLen = rawSlice.count
                        while trimmedLen > 0, unsafe rawSlice[trimmedLen - 1] == 0 {
                            trimmedLen -= 1
                        }
                        if trimmedLen > 0 {
                            let nameBytes = unsafe rawSlice.prefix(trimmedLen)
                            entryName = unsafe String(decoding: nameBytes, as: UTF8.self)
                        }
                    }

                    var devID: UInt32 = 0
                    var hasDevID = false
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                        guard cursor + MemoryLayout<Int32>.size <= entryEnd else { continue }
                        let rawDev = unsafe base.loadUnaligned(fromByteOffset: cursor, as: Int32.self)
                        devID = UInt32(bitPattern: rawDev)
                        hasDevID = true
                        cursor += MemoryLayout<Int32>.size
                    }

                    var objType: UInt32 = 0
                    var hasObjType = false
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                        guard cursor + MemoryLayout<UInt32>.size <= entryEnd else { continue }
                        objType = unsafe base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                        hasObjType = true
                        cursor += MemoryLayout<UInt32>.size
                    }

                    var fileID: UInt64 = 0
                    var hasFileID = false
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                        guard cursor + MemoryLayout<UInt64>.size <= entryEnd else { continue }
                        fileID = unsafe base.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                        hasFileID = true
                        cursor += MemoryLayout<UInt64>.size
                    }

                    var linkCount: UInt32 = 1
                    if (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 {
                        guard cursor + MemoryLayout<UInt32>.size <= entryEnd else { continue }
                        linkCount = unsafe base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                        cursor += MemoryLayout<UInt32>.size
                    }

                    var allocSize: Int64 = 0
                    var hasAllocSize = false
                    if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                        guard cursor + MemoryLayout<Int64>.size <= entryEnd else { continue }
                        allocSize = unsafe base.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                        hasAllocSize = true
                        cursor += MemoryLayout<Int64>.size
                    }

                    guard let name = entryName, name != ".", name != "..", hasObjType else {
                        continue
                    }

                    if objType == Darwin.VLNK.rawValue {
                        continue
                    }
                    if objType == Darwin.VDIR.rawValue {
                        if hasDevID, hasFileID {
                            let dirKey = FileObjectKey(deviceID: devID, fileID: fileID)
                            guard seenDirectories.insert(dirKey).inserted else { continue }
                        }
                        result.subdirectories.append(basePrefix + name)
                        continue
                    }
                    if objType == Darwin.VREG.rawValue, hasAllocSize, allocSize > 0 {
                        if linkCount > 1, hasDevID, hasFileID {
                            let fileKey = FileObjectKey(deviceID: devID, fileID: fileID)
                            guard seenHardlinks.insert(fileKey).inserted else { continue }
                        }
                        result.allocatedBytes &+= UInt64(allocSize)
                    }
                }
            }
        }

        return result
    }

    private static func writeAllBytes(_ data: Data, to fd: Int32, pathForError: String) throws(RackError) {
        if data.isEmpty {
            return
        }
        let result: Int32 = unsafe data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return 0 }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let written = unsafe Darwin.write(fd, base.advanced(by: totalWritten), remaining)
                if written < 0 {
                    let err = Darwin.errno
                    if err == Darwin.EINTR {
                        continue
                    }
                    return err
                }
                if written == 0 {
                    return Darwin.EIO
                }
                totalWritten += written
            }
            return 0
        }
        if result != 0 {
            throw .ioError(path: pathForError, detail: posixErrorMessage(result))
        }
    }

    private static func parseEndpoint(
        in dict: [String: Any],
        enableKey: String,
        hostKey: String,
        portKey: String
    ) -> SystemProxyEndpoint? {
        guard isEnabledNumber(dict[enableKey]) else {
            return nil
        }
        guard
            let rawHost = dict[hostKey] as? String,
            let port = extractPort(dict[portKey])
        else {
            return nil
        }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(port) else {
            return nil
        }
        return SystemProxyEndpoint(host: host, port: port)
    }

    private static func isEnabledNumber(_ value: Any?) -> Bool {
        if let number = value as? NSNumber {
            return number.intValue != 0
        }
        if let flag = value as? Bool {
            return flag
        }
        if let intVal = value as? Int {
            return intVal != 0
        }
        return false
    }

    private static func extractPort(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let intVal = value as? Int {
            return intVal
        }
        if let strVal = value as? String {
            return Int(strVal.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func posixErrorMessage(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        let rc = unsafe Darwin.strerror_r(code, &buffer, buffer.count)
        if rc == 0 {
            let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        return "POSIX error \(code)"
    }
}

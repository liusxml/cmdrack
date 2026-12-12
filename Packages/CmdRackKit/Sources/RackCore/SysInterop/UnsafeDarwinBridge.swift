import CFNetwork
import Darwin
public import Foundation
import GRDB
import SQLite3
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

    // MARK: - DarwinFileStat & Atomic Secure File Operations

    /// Returns the real user ID of the current process.
    public static func currentUserID() -> UInt32 {
        Darwin.getuid()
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

    // MARK: - Private Helpers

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
        if let cString = unsafe Darwin.strerror(code) {
            return unsafe String(cString: cString)
        }
        return "POSIX error \(code)"
    }
}

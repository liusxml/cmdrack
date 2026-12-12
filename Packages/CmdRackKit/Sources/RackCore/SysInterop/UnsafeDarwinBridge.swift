import Darwin
import Foundation

/// L1 system interop boundary.
/// This is the sole file in `RackCore` permitted to contain SE-0458 `unsafe` annotations.
public enum UnsafeDarwinBridge: Sendable {
    public struct SymlinkStatus: Sendable, Equatable {
        public let exists: Bool
        public let isSymlink: Bool
        public let ownerUID: UInt32?
    }

    /// Inspects a filesystem path using `lstat(2)` without following symbolic links.
    public static func inspectPath(_ path: String) -> SymlinkStatus {
        var st = Darwin.stat()
        let rc = unsafe Darwin.lstat(path, &st)
        guard rc == 0 else {
            return SymlinkStatus(exists: false, isSymlink: false, ownerUID: nil)
        }
        let isLink = (st.st_mode & Darwin.S_IFMT) == Darwin.S_IFLNK
        return SymlinkStatus(exists: true, isSymlink: isLink, ownerUID: st.st_uid)
    }

    /// Sets POSIX permissions (e.g. `0o600`) on an existing file.
    public static func setPermissions(_ mode: UInt16, atPath path: String) -> Int32 {
        unsafe Darwin.chmod(path, mode_t(mode))
    }

    /// Checks whether the given PTY file descriptor has terminal echo disabled (`!(c_lflag & ECHO)`).
    public static func isPTYEchoDisabled(fileDescriptor: Int32) -> Bool {
        var tty = Darwin.termios()
        guard unsafe Darwin.tcgetattr(fileDescriptor, &tty) == 0 else {
            return false
        }
        return (tty.c_lflag & tcflag_t(Darwin.ECHO)) == 0
    }
}

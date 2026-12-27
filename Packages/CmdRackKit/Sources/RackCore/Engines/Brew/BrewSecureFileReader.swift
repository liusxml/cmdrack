import Foundation
import System

/// Zero-`unsafe`, `O_NOFOLLOW` file-reading helpers shared across Brew disk engines.
internal enum BrewSecureFileReader: Sendable {
    /// Reads all bytes from `url` with `O_NOFOLLOW | O_CLOEXEC`.
    /// Returns `nil` only when the path does not exist (`ENOENT`); throws `configSymlinkDetected` on `ELOOP`.
    static func readDataNoFollow(at url: URL) throws(RackError) -> Data? {
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                FilePath(url.path),
                .readOnly,
                options: [.noFollow, .closeOnExec],
                retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .noSuchFileOrDirectory {
            return nil
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: target)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        defer { try? fd.close() }
        do {
            let handle = FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false)
            return try handle.readToEnd() ?? Data()
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    /// Reads up to `byteCount` leading bytes from `url` using `O_NOFOLLOW | O_CLOEXEC` without `mmap`.
    static func readPrefixNoFollow(at url: URL, byteCount: Int) -> Data? {
        guard byteCount > 0 else { return nil }
        guard
            let fd = try? FileDescriptor.open(
                FilePath(url.path),
                .readOnly,
                options: [.noFollow, .closeOnExec],
                retryOnInterrupt: true
            )
        else {
            return nil
        }
        defer { try? fd.close() }
        let handle = FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false)
        return try? handle.read(upToCount: byteCount)
    }
}

import Foundation
import GRDB
import System
import Testing

@testable import RackCore

@Suite("UnsafeDarwinBridge L1")
struct UnsafeDarwinBridgeTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("inspectPath reports metadata for files, symlinks, and missing paths")
    func inspectPathAndReadSymlink() throws {
        let dir = try makeTempDir(prefix: "lstat")
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("does-not-exist")
        let missingStatus = UnsafeDarwinBridge.inspectPath(missing.path)
        #expect(missingStatus.exists == false)
        #expect(missingStatus.isSymlink == false)
        #expect(missingStatus.ownerUID == nil)
        #expect(missingStatus.permissions == nil)
        #expect(missingStatus.inode == nil)

        let target = dir.appendingPathComponent("target.conf")
        try Data("key=value\n".utf8).write(to: target)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: target.path)

        let fileStatus = UnsafeDarwinBridge.inspectPath(target.path)
        #expect(fileStatus.exists == true)
        #expect(fileStatus.isSymlink == false)
        #expect(fileStatus.ownerUID == UnsafeDarwinBridge.currentUserID())
        #expect(fileStatus.permissions == 0o600)
        #expect(fileStatus.inode != nil)

        let link = dir.appendingPathComponent("link.conf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let linkStatus = UnsafeDarwinBridge.inspectPath(link.path)
        #expect(linkStatus.exists == true)
        #expect(linkStatus.isSymlink == true)
        let destination = try UnsafeDarwinBridge.readSymlinkDestination(atPath: link.path)
        #expect(destination == target.path)

        #expect(throws: RackError.self) {
            _ = try UnsafeDarwinBridge.readSymlinkDestination(atPath: target.path)
        }
        #expect(throws: RackError.self) {
            try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: missing.path)
        }
        #expect(UnsafeDarwinBridge.setPermissions(0o644, atPath: target.path) == 0)
        #expect(UnsafeDarwinBridge.setPermissions(0o600, atPath: missing.path) == -1)
    }

    @Test("createSecureFileAtomically writes 0600 file and atomically replaces existing content")
    func atomicSecureFileCreation() throws {
        let dir = try makeTempDir(prefix: "atomic")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("secret.env")
        let firstPayload = Data("http_proxy=http://user:pass@127.0.0.1:7890\n".utf8)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: target.path,
            permissions: 0o600,
            contents: firstPayload
        )

        let firstStat = UnsafeDarwinBridge.inspectPath(target.path)
        #expect(firstStat.exists == true)
        #expect(firstStat.permissions == 0o600)
        #expect(try Data(contentsOf: target) == firstPayload)

        let secondPayload = Data("http_proxy=http://127.0.0.1:8080\n".utf8)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: target.path,
            permissions: 0o600,
            contents: secondPayload
        )

        let secondStat = UnsafeDarwinBridge.inspectPath(target.path)
        #expect(secondStat.permissions == 0o600)
        #expect(try Data(contentsOf: target) == secondPayload)

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(entries == ["secret.env"])

        // Valid 240-byte destination basename must succeed without exceeding Darwin NAME_MAX (255 bytes).
        let longName = String(repeating: "a", count: 236) + ".env"
        let longTarget = dir.appendingPathComponent(longName)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: longTarget.path,
            permissions: 0o600,
            contents: secondPayload
        )
        #expect(UnsafeDarwinBridge.inspectPath(longTarget.path).permissions == 0o600)
        #expect(try Data(contentsOf: longTarget) == secondPayload)

        let invalidTarget = dir.appendingPathComponent("missing-subdir/secret.env")
        #expect(throws: RackError.self) {
            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: invalidTarget.path,
                permissions: 0o600,
                contents: firstPayload
            )
        }
    }

    @Test("appendBytesAtomically appends with 0600 permissions and rejects symlinks")
    func appendBytesAtomically() throws {
        let dir = try makeTempDir(prefix: "append")
        defer { try? FileManager.default.removeItem(at: dir) }

        let logFile = dir.appendingPathComponent("mcp.jsonl")
        try UnsafeDarwinBridge.appendBytesAtomically(Data("{\"n\":1}\n".utf8), toPath: logFile.path)
        try UnsafeDarwinBridge.appendBytesAtomically(Data("{\"n\":2}\n".utf8), toPath: logFile.path)
        try UnsafeDarwinBridge.appendBytesAtomically(Data(), toPath: logFile.path)

        let stat = UnsafeDarwinBridge.inspectPath(logFile.path)
        #expect(stat.permissions == 0o600)
        let content = try String(contentsOf: logFile, encoding: .utf8)
        #expect(content == "{\"n\":1}\n{\"n\":2}\n")

        let symlinkLog = dir.appendingPathComponent("symlink.jsonl")
        try FileManager.default.createSymbolicLink(at: symlinkLog, withDestinationURL: logFile)
        #expect(throws: RackError.self) {
            try UnsafeDarwinBridge.appendBytesAtomically(Data("{\"n\":3}\n".utf8), toPath: symlinkLog.path)
        }
    }

    @Test("isolateFileDescriptor duplicates with F_DUPFD_CLOEXEC and redirects source via dup2")
    func stdioIsolationViaPipes() throws {
        let primaryPipe = try FileDescriptor.pipe()
        let redirectPipe = try FileDescriptor.pipe()
        var primaryWriteClosed = false
        var redirectWriteClosed = false
        defer {
            try? primaryPipe.readEnd.close()
            if !primaryWriteClosed {
                try? primaryPipe.writeEnd.close()
            }
            try? redirectPipe.readEnd.close()
            if !redirectWriteClosed {
                try? redirectPipe.writeEnd.close()
            }
        }

        let isolatedFD = try UnsafeDarwinBridge.isolateFileDescriptor(
            primaryPipe.writeEnd,
            redirectingTo: redirectPipe.writeEnd,
            minimumDuplicateRawValue: 3
        )
        var isolatedClosed = false
        defer {
            if !isolatedClosed {
                try? isolatedFD.close()
            }
        }

        #expect(isolatedFD.rawValue >= 3)
        #expect(try UnsafeDarwinBridge.isCloseOnExecEnabled(for: isolatedFD) == true)

        try isolatedFD.writeAll("json-rpc-frame\n".utf8)
        try primaryPipe.writeEnd.writeAll("redirected-stderr\n".utf8)

        isolatedClosed = true
        try isolatedFD.close()
        primaryWriteClosed = true
        try primaryPipe.writeEnd.close()
        redirectWriteClosed = true
        try redirectPipe.writeEnd.close()

        let primaryHandle = FileHandle(fileDescriptor: primaryPipe.readEnd.rawValue, closeOnDealloc: false)
        let redirectHandle = FileHandle(fileDescriptor: redirectPipe.readEnd.rawValue, closeOnDealloc: false)
        let primaryData = try primaryHandle.readToEnd() ?? Data()
        let redirectData = try redirectHandle.readToEnd() ?? Data()

        #expect(String(decoding: primaryData, as: UTF8.self) == "json-rpc-frame\n")
        #expect(String(decoding: redirectData, as: UTF8.self) == "redirected-stderr\n")
    }

    @Test("enablePersistWAL configures SQLITE_FCNTL_PERSIST_WAL so WAL survives pool close")
    func sqlitePersistWAL() throws {
        let dir = try makeTempDir(prefix: "wal")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("test.db")
        var config = Configuration()
        config.prepareDatabase { db in
            if !db.configuration.readonly {
                try UnsafeDarwinBridge.enablePersistWAL(on: db)
            }
        }

        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO items (name) VALUES ('cmdrack')")
        }
        try pool.close()

        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        #expect(FileManager.default.fileExists(atPath: walURL.path) == true)
    }

    @Test("parseSystemProxyDictionary handles HTTP, HTTPS, SOCKS, IPv6, disabled flags, and exceptions")
    func parseSystemProxySettings() {
        let sample: [String: Any] = [
            "HTTPEnable": NSNumber(value: 1),
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": NSNumber(value: 7890),
            "HTTPSEnable": NSNumber(value: 1),
            "HTTPSProxy": "::1",
            "HTTPSPort": NSNumber(value: 7891),
            "SOCKSEnable": NSNumber(value: 1),
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": "1080",
            "ExceptionsList": ["localhost", "127.0.0.1", "  ", "*.local"],
            "ExcludeSimpleHostnames": NSNumber(value: 1),
        ]

        let parsed = UnsafeDarwinBridge.parseSystemProxyDictionary(sample)
        #expect(parsed?.hasAnyProxy == true)
        #expect(parsed?.http?.urlString(scheme: "http") == "http://127.0.0.1:7890")
        #expect(parsed?.https?.urlString(scheme: "http") == "http://[::1]:7891")
        #expect(parsed?.socks?.urlString(scheme: "socks5") == "socks5://127.0.0.1:1080")
        #expect(parsed?.exceptionsList == ["localhost", "127.0.0.1", "*.local"])
        #expect(parsed?.excludeSimpleHostnames == true)

        let disabled: [String: Any] = [
            "HTTPEnable": NSNumber(value: 0),
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": NSNumber(value: 7890),
            "HTTPSEnable": NSNumber(value: 1),
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": NSNumber(value: 99999),
        ]
        let parsedDisabled = UnsafeDarwinBridge.parseSystemProxyDictionary(disabled)
        #expect(parsedDisabled?.hasAnyProxy == false)
        #expect(parsedDisabled?.http == nil)
        #expect(parsedDisabled?.https == nil)

        // Smoke-test live CFNetwork bridge without assuming host proxy state.
        _ = UnsafeDarwinBridge.readSystemProxySettings()
    }

    @Test("isPTYEchoDisabled returns false cleanly for non-TTY descriptors")
    func nonTTYEchoCheck() throws {
        let pipe = try FileDescriptor.pipe()
        defer {
            try? pipe.readEnd.close()
            try? pipe.writeEnd.close()
        }
        #expect(UnsafeDarwinBridge.isPTYEchoDisabled(fileDescriptor: pipe.readEnd.rawValue) == false)
    }
}

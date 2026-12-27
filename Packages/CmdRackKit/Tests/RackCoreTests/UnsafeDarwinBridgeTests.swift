import Foundation
import GRDB
import Security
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

    @Test("fileFingerprint reports lstat metadata and detects replacement or missing paths")
    func fileFingerprintBehavior() throws {
        let dir = try makeTempDir(prefix: "fingerprint")
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("absent")
        #expect(UnsafeDarwinBridge.fileFingerprint(missing.path) == nil)

        let file = dir.appendingPathComponent("data.bin")
        try Data("hello".utf8).write(to: file)
        let fp1 = try #require(UnsafeDarwinBridge.fileFingerprint(file.path))
        #expect(fp1.size == 5)
        #expect(fp1.inode > 0)
        #expect(fp1.mtimeNS > 0)

        let link = dir.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linkFP = try #require(UnsafeDarwinBridge.fileFingerprint(link.path))
        #expect(linkFP.inode != fp1.inode)

        let replacement = dir.appendingPathComponent("data.bin.new")
        try Data("hello world!".utf8).write(to: replacement)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: replacement)
        let fp2 = try #require(UnsafeDarwinBridge.fileFingerprint(file.path))
        #expect(fp2 != fp1)
        #expect(fp2.size == 12)
    }

    @Test("verifyRSAPSSSHA512Signature validates X.509 SPKI and PKCS#1 RSA PEM keys and rejects tampering")
    func rsaPSSSHA512Verification() throws {
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
        ]
        let rawPrivateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, nil)
        let privateKey = try #require(rawPrivateKey)
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let rawPKCS1 = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        let pkcs1DER = try #require(rawPKCS1)

        let spkiDER = wrapRSAPKCS1InSPKI(pkcs1DER)
        let spkiPEM = encodePEM(label: "PUBLIC KEY", der: spkiDER)
        let pkcs1PEM = encodePEM(label: "RSA PUBLIC KEY", der: pkcs1DER)

        let message = Data("eyJhbGciOiJQUzUxMiIsImI2NCI6ZmFsc2V9.{\"formulae\":{}}".utf8)
        let rawSignature =
            SecKeyCreateSignature(
                privateKey,
                .rsaSignatureMessagePSSSHA512,
                message as CFData,
                nil
            ) as Data?
        let signature = try #require(rawSignature)

        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: spkiPEM,
                signingInput: message,
                signature: signature
            ) == true
        )
        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: pkcs1PEM,
                signingInput: message,
                signature: signature
            ) == true
        )

        let tamperedMessage = Data("eyJhbGciOiJQUzUxMiIsImI2NCI6ZmFsc2V9.{\"formulae\":{\"x\":1}}".utf8)
        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: spkiPEM,
                signingInput: tamperedMessage,
                signature: signature
            ) == false
        )

        var tamperedSig = signature
        tamperedSig[tamperedSig.count - 1] ^= 0xFF
        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: spkiPEM,
                signingInput: message,
                signature: tamperedSig
            ) == false
        )

        let rawOtherPrivateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, nil)
        let otherPrivateKey = try #require(rawOtherPrivateKey)
        let otherPublicKey = try #require(SecKeyCopyPublicKey(otherPrivateKey))
        let rawOtherPKCS1 = SecKeyCopyExternalRepresentation(otherPublicKey, nil) as Data?
        let otherPKCS1 = try #require(rawOtherPKCS1)
        let otherPEM = encodePEM(label: "PUBLIC KEY", der: wrapRSAPKCS1InSPKI(otherPKCS1))
        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: otherPEM,
                signingInput: message,
                signature: signature
            ) == false
        )

        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: Data("not-a-pem".utf8),
                signingInput: message,
                signature: signature
            ) == false
        )
        #expect(
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: spkiPEM,
                signingInput: message,
                signature: Data()
            ) == false
        )
    }

    @Test("dyldSharedCacheContains recognizes libSystem and rejects nonexistent paths")
    func dyldSharedCacheLookup() {
        #expect(UnsafeDarwinBridge.dyldSharedCacheContains(path: "/usr/lib/libSystem.B.dylib") == true)
        #expect(
            UnsafeDarwinBridge.dyldSharedCacheContains(
                path: "/nonexistent/cmdrack/missing.dylib"
            ) == false
        )
        #expect(UnsafeDarwinBridge.dyldSharedCacheContains(path: "") == false)
    }

    @Test("observeFileSystem delivers create/modify events and cleans up on cancellation")
    func observeFileSystemLifecycle() async throws {
        // Empty roots stream terminates immediately without hanging.
        var emptyCount = 0
        for await _ in UnsafeDarwinBridge.observeFileSystem(roots: [], fileLevel: true, latency: 0.05) {
            emptyCount += 1
        }
        #expect(emptyCount == 0)

        let dir = try makeTempDir(prefix: "fsevents")
        defer { try? FileManager.default.removeItem(at: dir) }
        let canonicalDir = dir.resolvingSymlinksInPath().standardizedFileURL
        let watchedFile = canonicalDir.appendingPathComponent("probe.txt")

        let stream = UnsafeDarwinBridge.observeFileSystem(
            roots: [dir.path],
            fileLevel: true,
            latency: 0.05
        )

        let writerTask = Task {
            try await Task.sleep(for: .milliseconds(150))
            try Data("v1".utf8).write(to: watchedFile)
            try await Task.sleep(for: .milliseconds(120))
            try Data("v2".utf8).write(to: watchedFile)
            try await Task.sleep(for: .milliseconds(120))
        }

        let collector = Task { () -> [UnsafeDarwinBridge.FSEventRecord] in
            var received: [UnsafeDarwinBridge.FSEventRecord] = []
            for await batch in stream {
                received.append(contentsOf: batch)
                if received.contains(where: { $0.path.hasSuffix("probe.txt") }) {
                    break
                }
            }
            return received
        }

        let timeoutTask = Task {
            try await Task.sleep(for: .seconds(5))
            collector.cancel()
        }

        let events = await collector.value
        timeoutTask.cancel()
        writerTask.cancel()
        try? await writerTask.value

        #expect(events.contains(where: { $0.path.hasSuffix("probe.txt") }))
    }

    @Test("measureDirectoryAllocatedBytes deduplicates hardlinks, skips unreadable subdirs, and ignores symlinks")
    func measureDirectoryAllocatedBytesBehavior() throws {
        let root = try makeTempDir(prefix: "bulksize")
        let external = try makeTempDir(prefix: "bulksize-ext")
        let unreadable = root.appendingPathComponent("locked", isDirectory: true)
        defer {
            _ = UnsafeDarwinBridge.setPermissions(0o755, atPath: unreadable.path)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: external)
        }

        // Write a 64 KiB file and a hardlink to it inside a nested directory.
        let primary = root.appendingPathComponent("payload.bin")
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let payload = Data(repeating: 0xAB, count: 65_536)
        try payload.write(to: primary)

        let baselineBytes = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: root.path)
        #expect(baselineBytes >= 65_536)

        // Adding a hardlink must NOT double-count allocated bytes.
        let hardlink = nested.appendingPathComponent("payload-hardlink.bin")
        try FileManager.default.linkItem(at: primary, to: hardlink)
        let afterHardlink = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: root.path)
        #expect(afterHardlink == baselineBytes)

        // Adding a symlink to a large external file must NOT follow or count the external target.
        let externalFile = external.appendingPathComponent("huge.bin")
        try Data(repeating: 0xCD, count: 512 * 1024).write(to: externalFile)
        let symlink = root.appendingPathComponent("ext-link.bin")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: externalFile)
        let afterSymlink = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: root.path)
        #expect(afterSymlink == baselineBytes)

        // Unreadable subdirectory (`chmod 000`) must be skipped without aborting the scan.
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        try Data(repeating: 0xEF, count: 32_768).write(to: unreadable.appendingPathComponent("secret.bin"))
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o000, atPath: unreadable.path)
        let afterLockedSubdir = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: root.path)
        #expect(afterLockedSubdir == baselineBytes)

        // Root symlink must fail closed rather than following the symlink.
        let rootLink = external.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: root)
        #expect(throws: RackError.self) {
            _ = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: rootLink.path)
        }
    }

    private func wrapRSAPKCS1InSPKI(_ pkcs1: Data) -> Data {
        // RFC 5280 SubjectPublicKeyInfo for rsaEncryption (1.2.840.113549.1.1.1, NULL params)
        let algorithmID: [UInt8] = [
            0x30, 0x0D,
            0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01,
            0x05, 0x00,
        ]
        var bitStringPayload = Data([0x00])
        bitStringPayload.append(pkcs1)
        let bitString = asn1TLV(tag: 0x03, content: bitStringPayload)
        var body = Data(algorithmID)
        body.append(bitString)
        return asn1TLV(tag: 0x30, content: body)
    }

    private func asn1TLV(tag: UInt8, content: Data) -> Data {
        var result = Data([tag])
        let len = content.count
        if len < 0x80 {
            result.append(UInt8(len))
        } else {
            var temp = len
            var lengthBytes: [UInt8] = []
            while temp > 0 {
                lengthBytes.append(UInt8(temp & 0xFF))
                temp >>= 8
            }
            result.append(UInt8(0x80 | lengthBytes.count))
            result.append(contentsOf: lengthBytes.reversed())
        }
        result.append(content)
        return result
    }

    private func encodePEM(label: String, der: Data) -> Data {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n".utf8)
    }

    @Test("inspectMountedVolume and isExternalStoragePathOnline detect root and unmounted /Volumes paths")
    func mountedVolumeInspection() throws {
        let dir = try makeTempDir(prefix: "statfs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let info = try #require(UnsafeDarwinBridge.inspectMountedVolume(atPath: dir.path))
        #expect(!info.mountPoint.isEmpty)
        #expect(info.availableBytes > 0)
        #expect(UnsafeDarwinBridge.inspectMountedVolume(atPath: "") == nil)
        #expect(UnsafeDarwinBridge.isExternalStoragePathOnline(dir.path) == true)
        #expect(
            UnsafeDarwinBridge.isExternalStoragePathOnline(
                "/Volumes/CmdRackMissingVol-\(UUID().uuidString)/sdks"
            ) == false
        )
    }

    @Test("measureDirectoryAllocatedBytes handles >300 subdirectories without hitting EMFILE")
    func measureDirectoryAllocatedBytesDeepFanout() throws {
        let root = try makeTempDir(prefix: "bulk-fanout")
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 0..<300 {
            let sub = root.appendingPathComponent("dir-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            if i == 0 || i == 299 {
                try Data(repeating: 0x42, count: 4_096).write(to: sub.appendingPathComponent("f.bin"))
            }
        }
        let bytes = try UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath: root.path)
        #expect(bytes >= 8_192)
    }
}

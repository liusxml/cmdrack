import Foundation
import RackCore
import Testing

@Suite("RackCore Bootstrap")
struct RackCoreBootstrapTests {
    @Test("Module version and URL scheme match spec")
    func moduleMetadata() {
        #expect(RackCoreInfo.version == "0.1.0")
        #expect(RackCoreInfo.urlScheme == "cmdrack")
    }

    @Test("Localized RackError resolves bundle.module description")
    func localizedErrorDescription() {
        let error = RackError.brewNotInstalled
        #expect(error.errorDescription?.isEmpty == false)
    }

    @Test("UnsafeDarwinBridge lstat detects symlinks without following")
    func lstatDetectsSymlink() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("cmdrack-lstat-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let target = dir.appendingPathComponent("real.txt")
        let link = dir.appendingPathComponent("link.txt")
        try "hello".write(to: target, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        let realStatus = UnsafeDarwinBridge.inspectPath(target.path)
        let linkStatus = UnsafeDarwinBridge.inspectPath(link.path)

        #expect(realStatus.exists == true)
        #expect(realStatus.isSymlink == false)
        #expect(linkStatus.exists == true)
        #expect(linkStatus.isSymlink == true)
    }
}

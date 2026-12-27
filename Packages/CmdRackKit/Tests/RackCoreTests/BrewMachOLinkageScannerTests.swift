import Foundation
import Testing

@testable import RackCore

@Suite("BrewMachOLinkageScanner")
struct BrewMachOLinkageScannerTests {
    private func appendU32(_ value: UInt32, to data: inout Data, littleEndian: Bool = true) {
        if littleEndian {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        } else {
            data.append(UInt8((value >> 24) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8(value & 0xFF))
        }
    }

    private func makeDylibCommand(cmd: UInt32, path: String) -> Data {
        var bytes = Array(path.utf8)
        bytes.append(0)
        let headerSize = 24
        let paddedSize = ((headerSize + bytes.count) + 7) & ~7
        var cmdData = Data()
        appendU32(cmd, to: &cmdData)
        appendU32(UInt32(paddedSize), to: &cmdData)
        appendU32(UInt32(headerSize), to: &cmdData)
        appendU32(0, to: &cmdData)
        appendU32(0, to: &cmdData)
        appendU32(0, to: &cmdData)
        cmdData.append(contentsOf: bytes)
        while cmdData.count < paddedSize { cmdData.append(0) }
        return cmdData
    }

    private func makeRPathCommand(_ path: String) -> Data {
        var bytes = Array(path.utf8)
        bytes.append(0)
        let headerSize = 12
        let paddedSize = ((headerSize + bytes.count) + 7) & ~7
        var cmdData = Data()
        appendU32(0x8000_001C, to: &cmdData)
        appendU32(UInt32(paddedSize), to: &cmdData)
        appendU32(UInt32(headerSize), to: &cmdData)
        cmdData.append(contentsOf: bytes)
        while cmdData.count < paddedSize { cmdData.append(0) }
        return cmdData
    }

    private func makeMachO64(
        cpuType: UInt32 = BrewMachOLinkageScanner.cpuTypeARM64,
        fileType: UInt32 = BrewMachOLinkageScanner.mhExecute,
        commands: [Data]
    ) -> Data {
        let sizeofcmds = commands.reduce(0) { $0 + $1.count }
        var out = Data()
        appendU32(BrewMachOLinkageScanner.mhMagic64, to: &out)
        appendU32(cpuType, to: &out)
        appendU32(0, to: &out)
        appendU32(fileType, to: &out)
        appendU32(UInt32(commands.count), to: &out)
        appendU32(UInt32(sizeofcmds), to: &out)
        appendU32(0, to: &out)
        appendU32(0, to: &out)
        for cmd in commands { out.append(cmd) }
        return out
    }

    private func makeFatBinary(slices: [(cpuType: UInt32, data: Data)]) -> Data {
        let headerSize = 8 + slices.count * 20
        var header = Data()
        appendU32(BrewMachOLinkageScanner.fatMagic, to: &header, littleEndian: false)
        appendU32(UInt32(slices.count), to: &header, littleEndian: false)
        var body = Data()
        var currentOffset = headerSize
        for slice in slices {
            appendU32(slice.cpuType, to: &header, littleEndian: false)
            appendU32(0, to: &header, littleEndian: false)
            appendU32(UInt32(currentOffset), to: &header, littleEndian: false)
            appendU32(UInt32(slice.data.count), to: &header, littleEndian: false)
            appendU32(0, to: &header, littleEndian: false)
            body.append(slice.data)
            currentOffset += slice.data.count
        }
        return header + body
    }

    @Test("Classifies system shared-cache libs, weak missing exemptions, @rpath variables, and broken dylibs")
    func linkageClassificationMatrix() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-macho-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let libDir = root.appendingPathComponent("lib", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)

        let localLib = libDir.appendingPathComponent("libpresent.dylib")
        try Data("stub".utf8).write(to: localLib)

        let execURL = binDir.appendingPathComponent("demo")
        let execData = makeMachO64(
            fileType: BrewMachOLinkageScanner.mhExecute,
            commands: [
                makeDylibCommand(cmd: 0x0C, path: "/usr/lib/libSystem.B.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "@loader_path/../lib/libpresent.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "@executable_path/../lib/libpresent.dylib"),
                makeDylibCommand(cmd: 0x8000_0018, path: "/opt/homebrew/opt/missing/lib/libweak.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "@rpath/libmissing_runtime.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "/opt/homebrew/opt/gone/lib/libbroken.dylib"),
                makeRPathCommand("@loader_path/../lib"),
            ]
        )
        try execData.write(to: execURL)

        let scanner = BrewMachOLinkageScanner()
        let report = try #require(scanner.scanBinary(at: execURL))
        #expect(report.systemDylibs.contains("/usr/lib/libSystem.B.dylib"))
        #expect(report.weakMissingDylibs.map(\.installName) == ["/opt/homebrew/opt/missing/lib/libweak.dylib"])
        #expect(report.variableDylibs.isEmpty)
        #expect(
            report.brokenDylibs.map(\.installName)
                == ["@rpath/libmissing_runtime.dylib", "/opt/homebrew/opt/gone/lib/libbroken.dylib"]
        )
        #expect(report.isHealthy == false)
    }

    @Test("Selects arm64 slice from Universal Fat binary and treats non-exec @executable_path as variable")
    func fatBinarySelectionAndNonExecutableRules() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let x86Slice = makeMachO64(
            cpuType: 0x0100_0007,
            fileType: 0x6,
            commands: [makeDylibCommand(cmd: 0x0C, path: "/opt/broken/x86only.dylib")]
        )
        let arm64Slice = makeMachO64(
            cpuType: BrewMachOLinkageScanner.cpuTypeARM64,
            fileType: 0x6,
            commands: [
                makeDylibCommand(cmd: 0x0D, path: "@rpath/libplug.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "/usr/lib/libSystem.B.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "@executable_path/../lib/libhost.dylib"),
                makeDylibCommand(cmd: 0x8000_001F, path: "@rpath/libplugin_reexport.dylib"),
            ]
        )
        let fatURL = root.appendingPathComponent("libplug.dylib")
        try makeFatBinary(slices: [(0x0100_0007, x86Slice), (BrewMachOLinkageScanner.cpuTypeARM64, arm64Slice)])
            .write(to: fatURL)

        let report = try #require(BrewMachOLinkageScanner().scanBinary(at: fatURL))
        #expect(report.cpuType == BrewMachOLinkageScanner.cpuTypeARM64)
        #expect(report.installID == "@rpath/libplug.dylib")
        #expect(report.brokenDylibs.isEmpty)
        #expect(report.isHealthy == true)
        #expect(
            Set(report.variableDylibs.map(\.installName))
                == Set(["@executable_path/../lib/libhost.dylib", "@rpath/libplugin_reexport.dylib"])
        )
    }

    @Test("scanKeg harvests MH_EXECUTE rpath hints and skips non-Mach-O and symlink files")
    func scanKegWithRPathHints() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-keg-\(UUID().uuidString)", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let libDir = root.appendingPathComponent("lib", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("not a macho".utf8).write(to: root.appendingPathComponent("README.txt"))
        let execURL = binDir.appendingPathComponent("tool")
        try makeMachO64(
            fileType: BrewMachOLinkageScanner.mhExecute,
            commands: [
                makeRPathCommand("@loader_path/../lib"),
                makeDylibCommand(cmd: 0x0C, path: "/usr/lib/libSystem.B.dylib"),
            ]
        ).write(to: execURL)

        let dylibURL = libDir.appendingPathComponent("libtool.dylib")
        try makeMachO64(
            fileType: 0x6,
            commands: [
                makeDylibCommand(cmd: 0x0C, path: "@rpath/libhelper.dylib"),
                makeDylibCommand(cmd: 0x20, path: "/opt/homebrew/opt/opt/lib/liblazy.dylib"),
            ]
        ).write(to: dylibURL)
        try Data("stub".utf8).write(to: libDir.appendingPathComponent("libhelper.dylib"))
        try FileManager.default.createSymbolicLink(
            at: binDir.appendingPathComponent("tool-alias"), withDestinationURL: execURL
        )

        let report = BrewMachOLinkageScanner().scanKeg(at: root)
        #expect(report.scannedBinaryCount == 2)
        #expect(report.isHealthy == true)
        #expect(report.brokenDylibs.isEmpty)
        #expect(report.variableDylibs.isEmpty)
        #expect(report.weakMissingDylibs.map(\.installName) == ["/opt/homebrew/opt/opt/lib/liblazy.dylib"])
    }

    @Test("Isolates rpath hints, handles weak @rpath & upward dylibs, rejects relative paths, checks cmdsize/magic")
    func machOHardeningChecks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-macho-harden-\(UUID().uuidString)", isDirectory: true)
        let libDir = root.appendingPathComponent("lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("stub".utf8).write(to: libDir.appendingPathComponent("libhinted.dylib"))

        // Truncated non-Mach-O file skipped before mmap.
        let tinyURL = root.appendingPathComponent("tiny")
        try Data([0x01, 0x02, 0x03]).write(to: tinyURL)
        #expect(BrewMachOLinkageScanner().scanBinary(at: tinyURL) == nil)

        // Executable MUST ignore external executableRPathHints, classify weak missing @rpath as weakMissing,
        // reject bare CWD-relative dylibs, and treat LC_LOAD_UPWARD_DYLIB as required (broken if missing).
        var badDylibCmd = Data()
        appendU32(0x0C, to: &badDylibCmd)
        appendU32(16, to: &badDylibCmd)  // invalid: < 24 bytes for dylib_command
        appendU32(8, to: &badDylibCmd)
        appendU32(0, to: &badDylibCmd)

        var badNameOffsetCmd = Data()
        appendU32(0x0C, to: &badNameOffsetCmd)
        appendU32(32, to: &badNameOffsetCmd)
        appendU32(12, to: &badNameOffsetCmd)  // invalid: < 24
        for _ in 0..<5 { appendU32(0, to: &badNameOffsetCmd) }

        let execURL = root.appendingPathComponent("exec_harden")
        try makeMachO64(
            fileType: BrewMachOLinkageScanner.mhExecute,
            commands: [
                makeDylibCommand(cmd: 0x0C, path: "@rpath/libhinted.dylib"),
                makeDylibCommand(cmd: 0x8000_0018, path: "@rpath/libweak_missing.dylib"),
                makeDylibCommand(cmd: 0x0C, path: "libcwd_relative.dylib"),
                makeDylibCommand(cmd: 0x8000_0023, path: "/opt/homebrew/opt/up/lib/libupward.dylib"),
                makeRPathCommand("relative/rpath"),
                badDylibCmd,
                badNameOffsetCmd,
            ]
        ).write(to: execURL)

        let report = try #require(
            BrewMachOLinkageScanner().scanBinary(at: execURL, executableRPathHints: [libDir.path])
        )
        #expect(report.weakMissingDylibs.map(\.installName) == ["@rpath/libweak_missing.dylib"])
        #expect(
            report.brokenDylibs.map(\.installName)
                == ["@rpath/libhinted.dylib", "libcwd_relative.dylib", "/opt/homebrew/opt/up/lib/libupward.dylib"]
        )
        let upward = try #require(report.brokenDylibs.first { $0.installName.hasSuffix("libupward.dylib") })
        #expect(upward.command == .loadUpwardDylib)
        #expect(report.brokenDylibs.first { $0.installName == "libcwd_relative.dylib" }?.resolvedPath == nil)
        #expect(report.variableDylibs.isEmpty)
    }
}

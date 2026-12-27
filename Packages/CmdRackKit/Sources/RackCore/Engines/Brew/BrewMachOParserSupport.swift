import Foundation

public enum MachOLoadCommandKind: String, Codable, Sendable, Equatable {
    case loadDylib = "LC_LOAD_DYLIB"
    case loadWeakDylib = "LC_LOAD_WEAK_DYLIB"
    case reexportDylib = "LC_REEXPORT_DYLIB"
    case lazyLoadDylib = "LC_LAZY_LOAD_DYLIB"
    case loadUpwardDylib = "LC_LOAD_UPWARD_DYLIB"
}

public struct MachOLinkageFinding: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(binaryPath)|\(command.rawValue)|\(installName)" }
    public let binaryPath: String
    public let installName: String
    public let resolvedPath: String?
    public let command: MachOLoadCommandKind
    public let reason: String

    public init(
        binaryPath: String,
        installName: String,
        resolvedPath: String?,
        command: MachOLoadCommandKind,
        reason: String
    ) {
        self.binaryPath = binaryPath
        self.installName = installName
        self.resolvedPath = resolvedPath
        self.command = command
        self.reason = reason
    }
}

public struct MachOBinaryLinkageReport: Codable, Sendable, Equatable, Identifiable {
    public var id: String { binaryPath }
    public let binaryPath: String
    public let fileType: UInt32
    public let cpuType: UInt32
    public let installID: String?
    public let rpaths: [String]
    public let linkedDylibs: [String]
    public let systemDylibs: [String]
    public let weakMissingDylibs: [MachOLinkageFinding]
    public let variableDylibs: [MachOLinkageFinding]
    public let brokenDylibs: [MachOLinkageFinding]

    public var isHealthy: Bool { brokenDylibs.isEmpty }
}

public struct BrewKegLinkageReport: Codable, Sendable, Equatable {
    public let kegPath: String
    public let scannedBinaryCount: Int
    public let binaries: [MachOBinaryLinkageReport]
    public let brokenDylibs: [MachOLinkageFinding]
    public let variableDylibs: [MachOLinkageFinding]
    public let weakMissingDylibs: [MachOLinkageFinding]
    public let systemDylibCount: Int

    public var isHealthy: Bool { brokenDylibs.isEmpty }

    public init(
        kegPath: String,
        scannedBinaryCount: Int,
        binaries: [MachOBinaryLinkageReport],
        brokenDylibs: [MachOLinkageFinding],
        variableDylibs: [MachOLinkageFinding],
        weakMissingDylibs: [MachOLinkageFinding],
        systemDylibCount: Int
    ) {
        self.kegPath = kegPath
        self.scannedBinaryCount = scannedBinaryCount
        self.binaries = binaries
        self.brokenDylibs = brokenDylibs
        self.variableDylibs = variableDylibs
        self.weakMissingDylibs = weakMissingDylibs
        self.systemDylibCount = systemDylibCount
    }
}

extension BrewMachOLinkageScanner {
    internal struct ParsedDependency {
        let kind: MachOLoadCommandKind
        let name: String
    }

    internal struct ParsedMachO {
        let cpuType: UInt32
        let fileType: UInt32
        let installID: String?
        let rpaths: [String]
        let dependencies: [ParsedDependency]
    }

    internal static func parsePreferredSlice(from data: Data) -> ParsedMachO? {
        guard data.count >= 8 else { return nil }
        let magicBE = readU32(data, at: 0, littleEndian: false)
        let magicLE = readU32(data, at: 0, littleEndian: true)

        if magicBE == fatMagic || magicBE == fatMagic64 || magicLE == fatMagic || magicLE == fatMagic64 {
            let little = (magicLE == fatMagic || magicLE == fatMagic64)
            let is64 = (magicBE == fatMagic64 || magicLE == fatMagic64)
            guard let sliceRange = preferredFatSliceRange(in: data, is64Bit: is64, littleEndian: little) else {
                return nil
            }
            return parseMachO64(data: data, sliceStart: sliceRange.lowerBound, sliceEnd: sliceRange.upperBound)
        }

        if magicLE == mhMagic64 || magicBE == mhMagic64 {
            return parseMachO64(data: data, sliceStart: 0, sliceEnd: data.count)
        }
        return nil
    }

    internal static func preferredFatSliceRange(
        in data: Data,
        is64Bit: Bool,
        littleEndian: Bool
    ) -> Range<Int>? {
        guard let nfatRaw = readU32(data, at: 4, littleEndian: littleEndian) else { return nil }
        let archCount = Int(nfatRaw)
        let entrySize = is64Bit ? 32 : 20
        var fallback: Range<Int>?

        for idx in 0..<min(archCount, 16) {
            let entryOffset = 8 + idx * entrySize
            guard entryOffset + entrySize <= data.count,
                let cpuType = readU32(data, at: entryOffset, littleEndian: littleEndian)
            else { break }
            let sliceOffset: UInt64
            let sliceSize: UInt64
            if is64Bit {
                guard let off = readU64(data, at: entryOffset + 8, littleEndian: littleEndian),
                    let sz = readU64(data, at: entryOffset + 16, littleEndian: littleEndian)
                else { continue }
                sliceOffset = off
                sliceSize = sz
            } else {
                guard let off = readU32(data, at: entryOffset + 8, littleEndian: littleEndian),
                    let sz = readU32(data, at: entryOffset + 12, littleEndian: littleEndian)
                else { continue }
                sliceOffset = UInt64(off)
                sliceSize = UInt64(sz)
            }
            guard sliceOffset <= UInt64(data.count),
                sliceSize <= UInt64(data.count) - sliceOffset
            else { continue }
            let start = Int(sliceOffset)
            let end = start + Int(sliceSize)
            if cpuType == cpuTypeARM64 { return start..<end }
            if fallback == nil { fallback = start..<end }
        }
        return fallback
    }

    internal static func parseMachO64(data: Data, sliceStart: Int, sliceEnd: Int) -> ParsedMachO? {
        guard sliceEnd - sliceStart >= 32 else { return nil }
        let rawLE = readU32(data, at: sliceStart, littleEndian: true)
        let rawBE = readU32(data, at: sliceStart, littleEndian: false)
        let littleEndian: Bool
        if rawLE == mhMagic64 {
            littleEndian = true
        } else if rawBE == mhMagic64 {
            littleEndian = false
        } else {
            return nil
        }

        guard let cpuType = readU32(data, at: sliceStart + 4, littleEndian: littleEndian),
            let fileType = readU32(data, at: sliceStart + 12, littleEndian: littleEndian),
            let ncmds = readU32(data, at: sliceStart + 16, littleEndian: littleEndian),
            let sizeofcmds = readU32(data, at: sliceStart + 20, littleEndian: littleEndian)
        else { return nil }

        let commandsStart = sliceStart + 32
        let commandsLimit = commandsStart + Int(min(UInt64(sizeofcmds), UInt64(sliceEnd - commandsStart)))

        var offset = commandsStart
        var installID: String?
        var rpaths: [String] = []
        var dependencies: [ParsedDependency] = []

        for _ in 0..<min(Int(ncmds), 4096) {
            guard offset + 8 <= commandsLimit,
                let cmd = readU32(data, at: offset, littleEndian: littleEndian),
                let cmdsize = readU32(data, at: offset + 4, littleEndian: littleEndian),
                cmdsize >= 8,
                Int(cmdsize) <= commandsLimit - offset
            else { break }

            let cmdEnd = offset + Int(cmdsize)
            switch cmd {
            case lcIDDylib:
                guard cmdsize >= 24,
                    let nameOffset = readU32(data, at: offset + 8, littleEndian: littleEndian),
                    nameOffset >= 24, Int(nameOffset) < Int(cmdsize)
                else { break }
                installID = readCString(data, start: offset + Int(nameOffset), limit: cmdEnd)
            case lcRPath:
                guard cmdsize >= 12,
                    let pathOffset = readU32(data, at: offset + 8, littleEndian: littleEndian),
                    pathOffset >= 12, Int(pathOffset) < Int(cmdsize)
                else { break }
                if let path = readCString(data, start: offset + Int(pathOffset), limit: cmdEnd), !path.isEmpty {
                    rpaths.append(path)
                }
            case lcLoadDylib, lcLoadWeakDylib, lcReexportDylib, lcLazyLoadDylib, lcLoadUpwardDylib:
                guard cmdsize >= 24,
                    let nameOffset = readU32(data, at: offset + 8, littleEndian: littleEndian),
                    nameOffset >= 24, Int(nameOffset) < Int(cmdsize)
                else { break }
                if let name = readCString(data, start: offset + Int(nameOffset), limit: cmdEnd), !name.isEmpty {
                    let kind: MachOLoadCommandKind =
                        switch cmd {
                        case lcLoadWeakDylib: .loadWeakDylib
                        case lcReexportDylib: .reexportDylib
                        case lcLazyLoadDylib: .lazyLoadDylib
                        case lcLoadUpwardDylib: .loadUpwardDylib
                        default: .loadDylib
                        }
                    dependencies.append(ParsedDependency(kind: kind, name: name))
                }
            default:
                break
            }
            offset = cmdEnd
        }

        return ParsedMachO(
            cpuType: cpuType,
            fileType: fileType,
            installID: installID,
            rpaths: rpaths,
            dependencies: dependencies
        )
    }

    internal static func readU32(_ data: Data, at offset: Int, littleEndian: Bool) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return littleEndian
            ? (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
            : ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
    }

    internal static func readU64(_ data: Data, at offset: Int, littleEndian: Bool) -> UInt64? {
        guard let w0 = readU32(data, at: offset, littleEndian: littleEndian),
            let w1 = readU32(data, at: offset + 4, littleEndian: littleEndian)
        else { return nil }
        return littleEndian ? (UInt64(w0) | (UInt64(w1) << 32)) : ((UInt64(w0) << 32) | UInt64(w1))
    }

    internal static func readCString(_ data: Data, start: Int, limit: Int) -> String? {
        guard start >= 0, start < limit, limit <= data.count else { return nil }
        var bytes: [UInt8] = []
        for idx in start..<limit {
            let byte = data[data.startIndex + idx]
            if byte == 0 { break }
            bytes.append(byte)
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}

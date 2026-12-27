public import Foundation

/// Pure-Swift, zero-`unsafe` Mach-O 64-bit and Universal (Fat) binary linkage scanner.
/// Mirrors Homebrew's linkage exemptions: dyld shared-cache system libs and missing weak/lazy
/// dylibs are exempt; unresolved `@rpath` and non-executable `@executable_path` references
/// are classified as `variableDylibs` rather than `brokenDylibs`.
public struct BrewMachOLinkageScanner: Sendable {
    public static let fatMagic: UInt32 = 0xCAFE_BABE
    public static let fatCigam: UInt32 = 0xBEBA_FECA
    public static let fatMagic64: UInt32 = 0xCAFE_BABF
    public static let fatCigam64: UInt32 = 0xBFBA_FECA
    public static let mhMagic64: UInt32 = 0xFEED_FACF
    public static let mhCigam64: UInt32 = 0xCFFA_EDFE
    public static let cpuTypeARM64: UInt32 = 0x0100_000C
    public static let mhExecute: UInt32 = 0x2

    internal static let lcLoadDylib: UInt32 = 0x0C
    internal static let lcIDDylib: UInt32 = 0x0D
    internal static let lcLoadWeakDylib: UInt32 = 0x8000_0018
    internal static let lcRPath: UInt32 = 0x8000_001C
    internal static let lcReexportDylib: UInt32 = 0x8000_001F
    internal static let lcLazyLoadDylib: UInt32 = 0x20
    internal static let lcLoadUpwardDylib: UInt32 = 0x8000_0023

    private let sharedCacheChecker: @Sendable (String) -> Bool
    private let fileExistsChecker: @Sendable (String) -> Bool

    public init(
        sharedCacheChecker: @escaping @Sendable (String) -> Bool = UnsafeDarwinBridge.dyldSharedCacheContains(path:),
        fileExistsChecker: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.sharedCacheChecker = sharedCacheChecker
        self.fileExistsChecker = fileExistsChecker
    }

    /// Scans all non-symlink Mach-O binaries inside a Formula Keg directory, harvesting
    /// `MH_EXECUTE` `LC_RPATH` entries as optional hints when resolving dylibs in the Keg.
    public func scanKeg(at kegURL: URL) -> BrewKegLinkageReport {
        let candidateFiles = Self.collectRegularFiles(under: kegURL)
        var parsedList: [(url: URL, header: ParsedMachO)] = []
        parsedList.reserveCapacity(candidateFiles.count)

        for fileURL in candidateFiles {
            guard Self.hasMachOMagicPrefix(at: fileURL),
                let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
                let parsed = Self.parsePreferredSlice(from: data)
            else {
                continue
            }
            parsedList.append((fileURL, parsed))
        }

        let execRPaths =
            parsedList
            .filter { $0.header.fileType == Self.mhExecute }
            .flatMap { item in
                item.header.rpaths.map { raw in
                    Self.expandPathTokens(raw, loaderURL: item.url, isExecutable: true)
                }
            }
            .compactMap(\.self)
        let uniqueExecRPaths = Array(Set(execRPaths)).sorted()

        var binaries: [MachOBinaryLinkageReport] = []
        var allBroken: [MachOLinkageFinding] = []
        var allVariable: [MachOLinkageFinding] = []
        var allWeakMissing: [MachOLinkageFinding] = []
        var systemCount = 0

        for item in parsedList.sorted(by: { $0.url.path < $1.url.path }) {
            let report = evaluate(
                parsed: item.header,
                binaryURL: item.url,
                executableRPathHints: uniqueExecRPaths
            )
            binaries.append(report)
            allBroken.append(contentsOf: report.brokenDylibs)
            allVariable.append(contentsOf: report.variableDylibs)
            allWeakMissing.append(contentsOf: report.weakMissingDylibs)
            systemCount += report.systemDylibs.count
        }

        return BrewKegLinkageReport(
            kegPath: kegURL.standardizedFileURL.path,
            scannedBinaryCount: binaries.count,
            binaries: binaries,
            brokenDylibs: allBroken,
            variableDylibs: allVariable,
            weakMissingDylibs: allWeakMissing,
            systemDylibCount: systemCount
        )
    }

    /// Parses and evaluates a single Mach-O or Universal (Fat) binary file.
    public func scanBinary(
        at binaryURL: URL,
        executableRPathHints: [String] = []
    ) -> MachOBinaryLinkageReport? {
        guard Self.hasMachOMagicPrefix(at: binaryURL),
            let data = try? Data(contentsOf: binaryURL, options: .mappedIfSafe),
            let parsed = Self.parsePreferredSlice(from: data)
        else {
            return nil
        }
        return evaluate(parsed: parsed, binaryURL: binaryURL, executableRPathHints: executableRPathHints)
    }

    // MARK: - Dylib Resolution

    private func evaluate(
        parsed: ParsedMachO,
        binaryURL: URL,
        executableRPathHints: [String]
    ) -> MachOBinaryLinkageReport {
        let isExecutable = parsed.fileType == Self.mhExecute
        let expandedRPaths =
            parsed.rpaths.compactMap {
                Self.expandPathTokens($0, loaderURL: binaryURL, isExecutable: isExecutable)
            } + (isExecutable ? [] : executableRPathHints)

        var linked: [String] = []
        var systemLibs: [String] = []
        var weakMissing: [MachOLinkageFinding] = []
        var variable: [MachOLinkageFinding] = []
        var broken: [MachOLinkageFinding] = []

        for dep in parsed.dependencies {
            linked.append(dep.name)
            let isWeak = dep.kind == .loadWeakDylib || dep.kind == .lazyLoadDylib

            if dep.name.hasPrefix("@executable_path/"), !isExecutable {
                variable.append(
                    MachOLinkageFinding(
                        binaryPath: binaryURL.path,
                        installName: dep.name,
                        resolvedPath: nil,
                        command: dep.kind,
                        reason: "Uses @executable_path inside a non-executable binary."
                    )
                )
                continue
            }

            if dep.name.hasPrefix("@rpath/") {
                let suffix = String(dep.name.dropFirst("@rpath/".count))
                let matched =
                    suffix.isEmpty
                    ? nil
                    : expandedRPaths.compactMap { rpath -> String? in
                        let candidate = URL(fileURLWithPath: rpath).appendingPathComponent(suffix).standardizedFileURL
                            .path
                        return isAvailable(candidate) ? candidate : nil
                    }.first
                if let matched {
                    if Self.isSystemPath(matched) || sharedCacheChecker(matched) {
                        systemLibs.append(matched)
                    }
                } else if isExecutable {
                    let finding = MachOLinkageFinding(
                        binaryPath: binaryURL.path,
                        installName: dep.name,
                        resolvedPath: nil,
                        command: dep.kind,
                        reason: isWeak
                            ? "Optional weak/lazy @rpath dylib is not present in executable rpaths."
                            : "Unresolved @rpath dependency in executable."
                    )
                    if isWeak {
                        weakMissing.append(finding)
                    } else {
                        broken.append(finding)
                    }
                } else {
                    variable.append(
                        MachOLinkageFinding(
                            binaryPath: binaryURL.path,
                            installName: dep.name,
                            resolvedPath: nil,
                            command: dep.kind,
                            reason: "Unresolved @rpath dependency (depends on runtime executable rpath)."
                        )
                    )
                }
                continue
            }

            if !dep.name.hasPrefix("@"), !dep.name.hasPrefix("/") {
                let finding = MachOLinkageFinding(
                    binaryPath: binaryURL.path,
                    installName: dep.name,
                    resolvedPath: nil,
                    command: dep.kind,
                    reason: "Relative dylib path cannot be resolved safely without a loader token."
                )
                if isWeak {
                    weakMissing.append(finding)
                } else {
                    broken.append(finding)
                }
                continue
            }

            let resolved: String
            if let expanded = Self.expandPathTokens(dep.name, loaderURL: binaryURL, isExecutable: isExecutable) {
                resolved = expanded
            } else {
                variable.append(
                    MachOLinkageFinding(
                        binaryPath: binaryURL.path,
                        installName: dep.name,
                        resolvedPath: nil,
                        command: dep.kind,
                        reason: "Dynamic loader token cannot be resolved statically."
                    )
                )
                continue
            }

            let inSharedCache = sharedCacheChecker(resolved)
            if inSharedCache || fileExistsChecker(resolved) {
                if inSharedCache || Self.isSystemPath(resolved) {
                    systemLibs.append(resolved)
                }
            } else if isWeak {
                weakMissing.append(
                    MachOLinkageFinding(
                        binaryPath: binaryURL.path,
                        installName: dep.name,
                        resolvedPath: resolved,
                        command: dep.kind,
                        reason: "Optional weak/lazy dylib is not present on disk."
                    )
                )
            } else {
                broken.append(
                    MachOLinkageFinding(
                        binaryPath: binaryURL.path,
                        installName: dep.name,
                        resolvedPath: resolved,
                        command: dep.kind,
                        reason: "Referenced dynamic library is missing."
                    )
                )
            }
        }

        return MachOBinaryLinkageReport(
            binaryPath: binaryURL.path,
            fileType: parsed.fileType,
            cpuType: parsed.cpuType,
            installID: parsed.installID,
            rpaths: parsed.rpaths,
            linkedDylibs: linked,
            systemDylibs: systemLibs,
            weakMissingDylibs: weakMissing,
            variableDylibs: variable,
            brokenDylibs: broken
        )
    }

    private func isAvailable(_ path: String) -> Bool {
        sharedCacheChecker(path) || fileExistsChecker(path)
    }

    private static func isSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/Library/")
    }

    private static func expandPathTokens(_ raw: String, loaderURL: URL, isExecutable: Bool) -> String? {
        if raw.hasPrefix("@loader_path/") {
            let rel = String(raw.dropFirst("@loader_path/".count))
            return loaderURL.deletingLastPathComponent().appendingPathComponent(rel).standardizedFileURL.path
        }
        if raw == "@loader_path" {
            return loaderURL.deletingLastPathComponent().standardizedFileURL.path
        }
        if raw.hasPrefix("@executable_path/") {
            guard isExecutable else { return nil }
            let rel = String(raw.dropFirst("@executable_path/".count))
            return loaderURL.deletingLastPathComponent().appendingPathComponent(rel).standardizedFileURL.path
        }
        if raw == "@executable_path" {
            guard isExecutable else { return nil }
            return loaderURL.deletingLastPathComponent().standardizedFileURL.path
        }
        if raw.hasPrefix("@") {
            return nil
        }
        guard raw.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: raw).standardizedFileURL.path
    }

    private static func hasMachOMagicPrefix(at fileURL: URL) -> Bool {
        guard let prefix = BrewSecureFileReader.readPrefixNoFollow(at: fileURL, byteCount: 4), prefix.count == 4,
            let magicBE = readU32(prefix, at: 0, littleEndian: false),
            let magicLE = readU32(prefix, at: 0, littleEndian: true)
        else { return false }
        return magicBE == fatMagic || magicBE == fatMagic64 || magicLE == fatMagic || magicLE == fatMagic64
            || magicLE == mhMagic64 || magicBE == mhMagic64
    }

    private static func collectRegularFiles(under rootURL: URL) -> [URL] {
        guard
            let enumerator = FileManager.default.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension == "dSYM" {
                enumerator.skipDescendants()
                continue
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isRegularFile == true {
                files.append(url)
            }
        }
        return files
    }
}

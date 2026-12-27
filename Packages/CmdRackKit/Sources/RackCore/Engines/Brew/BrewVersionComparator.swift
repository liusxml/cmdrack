public import Foundation

/// Parsed Homebrew Formula or Cask version capturing base version, `_<revision>` suffix, and `HEAD` builds.
public struct ParsedBrewVersion: Sendable, Equatable {
    public let raw: String
    public let base: String
    public let revision: Int
    public let isHEAD: Bool

    public init(raw: String, base: String, revision: Int, isHEAD: Bool) {
        self.raw = raw
        self.base = base
        self.revision = revision
        self.isHEAD = isHEAD
    }
}

private struct CaskInfoPlistDTO: Decodable, Sendable {
    let cfBundleShortVersionString: String?
    let cfBundleVersion: String?

    enum CodingKeys: String, CodingKey {
        case cfBundleShortVersionString = "CFBundleShortVersionString"
        case cfBundleVersion = "CFBundleVersion"
    }
}

/// Pure-Swift Homebrew 7.0.22 version comparator and `auto_updates` `.app/Contents/Info.plist` reader.
/// Uses `PropertyListDecoder` exclusively (zero subprocesses, zero `unsafe`, zero `PropertyListSerialization`).
public enum BrewVersionComparator: Sendable {
    public static func parse(_ rawVersion: String) -> ParsedBrewVersion {
        let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHEAD = trimmed == "HEAD" || trimmed.hasPrefix("HEAD-") || trimmed.hasPrefix("HEAD_")
        if isHEAD {
            return ParsedBrewVersion(raw: trimmed, base: trimmed, revision: 0, isHEAD: true)
        }
        if let underscore = trimmed.lastIndex(of: "_") {
            let suffix = trimmed[trimmed.index(after: underscore)...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }), let rev = Int(suffix), rev >= 0 {
                let base = String(trimmed[..<underscore])
                if !base.isEmpty {
                    return ParsedBrewVersion(raw: trimmed, base: base, revision: rev, isHEAD: false)
                }
            }
        }
        return ParsedBrewVersion(raw: trimmed, base: trimmed, revision: 0, isHEAD: false)
    }

    /// Evaluates whether an installed Formula or Cask is outdated relative to catalog metadata.
    ///
    /// Rules aligned with Homebrew 7.0.22:
    /// - `disabled == true` short-circuits to `false`.
    /// - `HEAD-*` builds are skipped unless `forceHEAD == true`.
    /// - `auto_updates` casks are skipped unless `greedy == true`, in which case `.app/Contents/Info.plist`
    ///   is checked via `PropertyListDecoder`.
    /// - Ascending `version_scheme` bump marks outdated on any version/revision mismatch.
    /// - Equal base versions break ties by `revision`.
    public static func isOutdated(
        installedVersion: String,
        installedVersionScheme: Int = 0,
        catalogVersion: String,
        catalogVersionScheme: Int = 0,
        catalogRevision: Int = 0,
        disabled: Bool = false,
        autoUpdates: Bool = false,
        greedy: Bool = false,
        forceHEAD: Bool = false,
        appPaths: [String] = [],
        appVersionReader: (URL) -> String? = readAppBundleVersion(at:)
    ) -> Bool {
        if disabled {
            return false
        }
        let installed = parse(installedVersion)
        let catalog = parse(catalogVersion)
        guard !installed.raw.isEmpty, !catalog.raw.isEmpty else {
            return false
        }
        if catalog.raw.lowercased() == "latest" || installed.raw.lowercased() == "latest" {
            return false
        }
        if installed.isHEAD {
            return forceHEAD && installed.raw != catalog.raw
        }

        let effectiveCatalogRevision = max(catalog.revision, max(0, catalogRevision))
        if autoUpdates {
            guard greedy else {
                return false
            }
            for rawPath in appPaths {
                if let bundleVersion = appVersionReader(URL(fileURLWithPath: rawPath, isDirectory: true)) {
                    let parsedBundle = parse(bundleVersion)
                    let targetBase: String
                    if !parsedBundle.base.contains(","), let comma = catalog.base.firstIndex(of: ",") {
                        targetBase = String(catalog.base[..<comma])
                    } else {
                        targetBase = catalog.base
                    }
                    switch compareBaseVersions(parsedBundle.base, targetBase) {
                    case .orderedAscending:
                        return true
                    case .orderedDescending:
                        return false
                    case .orderedSame:
                        return effectiveCatalogRevision > parsedBundle.revision
                    }
                }
            }
        }

        if catalogVersionScheme > installedVersionScheme {
            return installed.base != catalog.base || installed.revision != effectiveCatalogRevision
        }
        if catalogVersionScheme < installedVersionScheme {
            return false
        }

        switch compareBaseVersions(installed.base, catalog.base) {
        case .orderedAscending:
            return true
        case .orderedDescending:
            return false
        case .orderedSame:
            return effectiveCatalogRevision > installed.revision
        }
    }

    /// Reads `CFBundleShortVersionString` (falling back to `CFBundleVersion`) from `<appURL>/Contents/Info.plist`
    /// using `PropertyListDecoder` and refusing symlinks.
    public static func readAppBundleVersion(at appURL: URL) -> String? {
        let plistURL =
            appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(plistURL.path)
        guard status.exists, !status.isSymlink,
            let data = try? BrewSecureFileReader.readDataNoFollow(at: plistURL)
        else {
            return nil
        }
        guard let decoded = try? PropertyListDecoder().decode(CaskInfoPlistDTO.self, from: data) else {
            return nil
        }
        if let short = nonEmptyTrimmed(decoded.cfBundleShortVersionString) {
            return short
        }
        return nonEmptyTrimmed(decoded.cfBundleVersion)
    }

    /// Compares two base Homebrew versions (handling dotted segments, comma-separated Cask suffixes,
    /// numeric vs alphanumeric tokens, and pre-release tags like `alpha`, `beta`, `pre`, `rc`).
    public static func compareBaseVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs == rhs {
            return .orderedSame
        }
        let leftParts = lhs.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let rightParts = rhs.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let partCount = max(leftParts.count, rightParts.count)

        for idx in 0..<partCount {
            let lPart = idx < leftParts.count ? leftParts[idx] : ""
            let rPart = idx < rightParts.count ? rightParts[idx] : ""
            let result = compareSingleVersionSegment(lPart, rPart)
            if result != .orderedSame {
                return result
            }
        }
        return .orderedSame
    }

    private enum VersionToken: Equatable {
        case numeric(Int)
        case preRelease(rank: Int, suffix: String)
        case patch(Int)
        case word(String)

        var categoryRank: Int {
            switch self {
            case .preRelease: -1
            case .numeric: 0
            case .word: 1
            case .patch: 2
            }
        }
    }

    private static func compareSingleVersionSegment(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lTokens = tokenize(lhs)
        let rTokens = tokenize(rhs)
        let count = max(lTokens.count, rTokens.count)

        for idx in 0..<count {
            if idx >= lTokens.count {
                if isZeroToken(rTokens[idx]) { continue }
                return rTokens[idx].categoryRank < 0 ? .orderedDescending : .orderedAscending
            }
            if idx >= rTokens.count {
                if isZeroToken(lTokens[idx]) { continue }
                return lTokens[idx].categoryRank < 0 ? .orderedAscending : .orderedDescending
            }
            let cmp = compareTokens(lTokens[idx], rTokens[idx])
            if cmp != .orderedSame {
                return cmp
            }
        }
        return .orderedSame
    }

    private static func isZeroToken(_ token: VersionToken) -> Bool {
        if case .numeric(0) = token { return true }
        return false
    }

    private static func compareTokens(_ lhs: VersionToken, _ rhs: VersionToken) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        switch (lhs, rhs) {
        case let (.numeric(a), .numeric(b)):
            return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
        case let (.preRelease(rA, sA), .preRelease(rB, sB)):
            if rA != rB { return rA < rB ? .orderedAscending : .orderedDescending }
            return sA.compare(sB, options: [.numeric])
        case let (.patch(a), .patch(b)):
            return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
        case let (.word(a), .word(b)):
            return a.compare(b, options: [.numeric])
        default:
            return lhs.categoryRank < rhs.categoryRank ? .orderedAscending : .orderedDescending
        }
    }

    private static func tokenize(_ segment: String) -> [VersionToken] {
        let scalars = Array(segment.lowercased().unicodeScalars)
        var tokens: [VersionToken] = []
        var i = 0

        while i < scalars.count {
            let s = scalars[i]
            if s == "." || s == "-" || s == "+" || s == "_" {
                i += 1
                continue
            }
            if isDigit(s) {
                var value = 0
                var overflowed = false
                var raw = ""
                while i < scalars.count && isDigit(scalars[i]) {
                    let digit = Int(scalars[i].value - 0x30)
                    raw.append(Character(scalars[i]))
                    if !overflowed && value <= (Int.max - digit) / 10 {
                        value = value * 10 + digit
                    } else {
                        overflowed = true
                    }
                    i += 1
                }
                tokens.append(overflowed ? .word(raw) : .numeric(value))
                continue
            }
            var word = ""
            while i < scalars.count && isLetter(scalars[i]) {
                word.append(Character(scalars[i]))
                i += 1
            }
            if word.isEmpty {
                i += 1
                continue
            }
            switch word {
            case "alpha", "a": tokens.append(.preRelease(rank: 0, suffix: word))
            case "beta", "b": tokens.append(.preRelease(rank: 1, suffix: word))
            case "pre": tokens.append(.preRelease(rank: 2, suffix: word))
            case "rc": tokens.append(.preRelease(rank: 3, suffix: word))
            case "p", "patch":
                var patchNumber = 0
                while i < scalars.count && isDigit(scalars[i]) {
                    let digit = Int(scalars[i].value - 0x30)
                    if patchNumber <= (Int.max - digit) / 10 {
                        patchNumber = patchNumber * 10 + digit
                    } else {
                        patchNumber = Int.max
                    }
                    i += 1
                }
                tokens.append(.patch(patchNumber))
            default:
                tokens.append(.word(word))
            }
        }
        return tokens
    }

    private static func isDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isLetter(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x61 && scalar.value <= 0x7A) || (scalar.value >= 0x41 && scalar.value <= 0x5A)
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

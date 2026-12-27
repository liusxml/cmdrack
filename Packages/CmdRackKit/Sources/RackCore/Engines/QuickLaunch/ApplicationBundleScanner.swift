public import Foundation

extension QuickLaunchEngine {
    // MARK: - Static Alias Validation & Generation

    public static func isReservedAlias(_ alias: String) -> Bool {
        reservedAliases.contains(alias.lowercased())
    }

    public static func isValidAliasFormat(_ alias: String) -> Bool {
        let lower = alias.lowercased()
        guard lower.count >= 2 && lower.count <= 16 else { return false }
        guard let first = lower.unicodeScalars.first, first.value >= 0x61 && first.value <= 0x7A else {
            return false
        }
        for scalar in lower.unicodeScalars.dropFirst() {
            let v = scalar.value
            let allowed =
                (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || scalar == "-"
                || scalar == "_"
            if !allowed {
                return false
            }
        }
        return true
    }

    /// Splits an app display name on non-alphanumeric delimiters and CamelCase boundaries.
    public static func tokenizeAppNameWords(_ appName: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(appName)

        for index in chars.indices {
            let char = chars[index]
            if !(char.isASCII && (char.isLetter || char.isNumber)) {
                if !current.isEmpty {
                    words.append(current.lowercased())
                    current = ""
                }
                continue
            }

            if !current.isEmpty {
                let prev = chars[index - 1]
                let nextIsLower = (index + 1 < chars.count) && chars[index + 1].isLowercase
                let camelSplit =
                    (prev.isLowercase && char.isUppercase)
                    || (prev.isUppercase && char.isUppercase && nextIsLower)
                    || (prev.isLetter != char.isLetter)
                if camelSplit {
                    words.append(current.lowercased())
                    current = ""
                }
            }
            current.append(char)
        }

        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words
    }

    /// Deterministically suggests a short, collision-free, non-reserved alias for an application name.
    public static func suggestAlias(
        forAppName appName: String,
        existingAliases: Set<String>
    ) -> String? {
        let existingLower = Set(existingAliases.map { $0.lowercased() })
        let candidates = buildCandidateAliases(forAppName: appName)

        for candidate in candidates {
            if isValidAliasFormat(candidate) && !isReservedAlias(candidate) && !existingLower.contains(candidate) {
                return candidate
            }
        }

        // Deterministic numeric fallback using first valid stem.
        let letterWords = tokenizeAppNameWords(appName).filter { word in
            word.first.map { $0.isLetter } ?? false
        }
        let stemSource = letterWords.joined()
        let baseStem: String
        if stemSource.count >= 2 {
            baseStem = String(stemSource.prefix(3))
        } else {
            return nil
        }

        for suffix in 2...99 {
            let candidate = "\(baseStem)\(suffix)"
            if isValidAliasFormat(candidate) && !isReservedAlias(candidate) && !existingLower.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    internal static func buildCandidateAliases(forAppName appName: String) -> [String] {
        let words = tokenizeAppNameWords(appName).filter { word in
            word.first.map { $0.isLetter } ?? false
        }
        guard !words.isEmpty else { return [] }

        var candidates: [String] = []
        var seen: Set<String> = []

        func add(_ value: String) {
            let lower = value.lowercased()
            if seen.insert(lower).inserted {
                candidates.append(lower)
            }
        }

        if words.count >= 2 {
            let initials = String(words.prefix(4).compactMap(\.first))
            add(initials)

            let first = words[0]
            let second = words[1]
            if first.count >= 2, let s0 = second.first {
                add(String(first.prefix(2)) + String(s0))
            }
            if let f0 = first.first, second.count >= 2 {
                add(String(f0) + String(second.prefix(2)))
            }
            if let f0 = first.first {
                let secondConsonants = consonants(in: second)
                if secondConsonants.count >= 2 {
                    add(String(f0) + String(secondConsonants.prefix(2)))
                }
            }
            let joined = words.joined()
            if joined.count >= 3 {
                add(String(joined.prefix(3)))
            }
            if joined.count >= 4 {
                add(String(joined.prefix(4)))
            }
        } else {
            let word = words[0]
            if word.count >= 2 {
                add(String(word.prefix(2)))
            }
            if word.count >= 3 {
                add(String(word.prefix(3)))
            }
            let wordConsonants = consonants(in: word)
            if wordConsonants.count >= 2 {
                add(String(wordConsonants.prefix(2)))
            }
            if wordConsonants.count >= 3 {
                add(String(wordConsonants.prefix(3)))
            }
            if word.count >= 4 {
                add(String(word.prefix(4)))
            }
            if word.count >= 5 {
                add(String(word.prefix(5)))
            }
        }

        return candidates
    }

    internal static func consonants(in word: String) -> [Character] {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        var result: [Character] = []
        for (index, char) in word.enumerated() where char.isLetter {
            if index == 0 || !vowels.contains(char) {
                result.append(char)
            }
        }
        return result
    }

    // MARK: - 1. `.app` Bundle Scanning & In-Memory Index

    /// Scans `defaultApplicationsDirectoryURL` (`/Applications`), `homebrewCaskAppDirURL`,
    /// and `~/Applications` for top-level `.app` bundles and reads their `Info.plist` metadata.
    @discardableResult
    public func scanInstalledApplications() -> [InstalledAppRecord] {
        let userAppsURL = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let candidateDirs = [
            paths.defaultApplicationsDirectoryURL,
            paths.homebrewCaskAppDirURL,
            userAppsURL,
        ]

        var visitedDirs: Set<String> = []
        var appsByPath: [String: InstalledAppRecord] = [:]
        let fileManager = FileManager.default

        for dirURL in candidateDirs {
            let normalizedDir = dirURL.standardizedFileURL.path
            guard visitedDirs.insert(normalizedDir).inserted else { continue }
            guard
                let contents = try? fileManager.contentsOfDirectory(
                    at: dirURL,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }

            for itemURL in contents where itemURL.pathExtension.lowercased() == "app" {
                let normalizedAppPath = itemURL.standardizedFileURL.path
                guard appsByPath[normalizedAppPath] == nil else { continue }
                let record = Self.readAppBundleRecord(at: itemURL)
                appsByPath[normalizedAppPath] = record
            }
        }

        let sorted = appsByPath.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        self.scannedApps = sorted
        return sorted
    }

    /// Reads display name, bundle identifier, and version from `<App>.app/Contents/Info.plist`
    /// using safe `PropertyListDecoder` (no `AppKit`, no `UnsafeMutablePointer`).
    public static func readAppBundleRecord(at appBundleURL: URL) -> InstalledAppRecord {
        let normalizedURL = appBundleURL.standardizedFileURL
        let fallbackName = normalizedURL.deletingPathExtension().lastPathComponent
        let plistURL =
            normalizedURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)

        if let data = try? Data(contentsOf: plistURL),
            let info = try? PropertyListDecoder().decode(AppBundleInfoPlist.self, from: data)
        {
            let resolvedName =
                nonEmpty(info.displayName)
                ?? nonEmpty(info.bundleName)
                ?? fallbackName
            let resolvedVersion =
                nonEmpty(info.shortVersionString)
                ?? nonEmpty(info.bundleVersion)
            return InstalledAppRecord(
                name: resolvedName,
                path: normalizedURL.path,
                bundleID: nonEmpty(info.bundleIdentifier),
                version: resolvedVersion
            )
        }

        return InstalledAppRecord(
            name: fallbackName,
            path: normalizedURL.path,
            bundleID: nil,
            version: nil
        )
    }
}

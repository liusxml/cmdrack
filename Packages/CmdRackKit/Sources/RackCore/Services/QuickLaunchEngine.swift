public import Foundation

// MARK: - Search & Sync Result Models

public enum QuickLaunchMatchTier: Int, Codable, Sendable, Equatable, Comparable {
    case exactAlias = 0
    case aliasPrefix = 1
    case appNamePrefix = 2
    case appNameInitials = 3
    case appNameSubstring = 4
    case appNameFuzzy = 5
    case defaultOrder = 6

    public static func < (lhs: QuickLaunchMatchTier, rhs: QuickLaunchMatchTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct QuickLaunchSearchItem: Sendable, Equatable, Identifiable {
    public var id: String { app.path }
    public let app: InstalledAppRecord
    public let matchedAlias: LaunchAlias?
    public let aliases: [LaunchAlias]
    public let matchTier: QuickLaunchMatchTier
    public let score: Int

    public init(
        app: InstalledAppRecord,
        matchedAlias: LaunchAlias?,
        aliases: [LaunchAlias],
        matchTier: QuickLaunchMatchTier,
        score: Int
    ) {
        self.app = app
        self.matchedAlias = matchedAlias
        self.aliases = aliases
        self.matchTier = matchTier
        self.score = score
    }
}

public enum AliasValidationIssue: Sendable, Equatable {
    case empty
    case invalidFormat
    case reservedCommand(String)
    case alreadyInUse(existingTargetPath: String)
}

public struct CaskAliasSyncSummary: Sendable, Equatable {
    public let created: [LaunchAlias]
    public let updated: [LaunchAlias]
    public let removed: [LaunchAlias]
    public let skippedNonAppTokens: [String]
    public let shellSynced: Bool

    public init(
        created: [LaunchAlias] = [],
        updated: [LaunchAlias] = [],
        removed: [LaunchAlias] = [],
        skippedNonAppTokens: [String] = [],
        shellSynced: Bool = false
    ) {
        self.created = created
        self.updated = updated
        self.removed = removed
        self.skippedNonAppTokens = skippedNonAppTokens
        self.shellSynced = shellSynced
    }

    public var hasChanges: Bool {
        !created.isEmpty || !updated.isEmpty || !removed.isEmpty
    }
}

// MARK: - Immutable In-Memory Search Index

/// Pre-indexed immutable snapshot of installed `.app` bundles and enabled `LaunchAlias` entries
/// designed for sub-millisecond (`P95 < 5 ms`) ranking in the `QuickLauncher` floating panel.
public struct QuickLaunchIndex: Sendable, Equatable {
    private struct IndexedAlias: Sendable, Equatable {
        let record: LaunchAlias
        let lower: String
    }

    private final class IndexedEntry: Sendable, Equatable {
        let app: InstalledAppRecord
        let nameLower: String
        let bundleIDLower: String
        let words: [String]
        let initials: String
        let aliases: [IndexedAlias]
        let aliasRecords: [LaunchAlias]
        let primaryAliasLower: String?
        let nameCharMask: UInt32
        let bundleCharMask: UInt32
        let initialsCharMask: UInt32
        let nameSortRank: Int

        init(
            app: InstalledAppRecord,
            nameLower: String,
            bundleIDLower: String,
            words: [String],
            initials: String,
            aliases: [IndexedAlias],
            aliasRecords: [LaunchAlias],
            primaryAliasLower: String?,
            nameCharMask: UInt32,
            bundleCharMask: UInt32,
            initialsCharMask: UInt32,
            nameSortRank: Int
        ) {
            self.app = app
            self.nameLower = nameLower
            self.bundleIDLower = bundleIDLower
            self.words = words
            self.initials = initials
            self.aliases = aliases
            self.aliasRecords = aliasRecords
            self.primaryAliasLower = primaryAliasLower
            self.nameCharMask = nameCharMask
            self.bundleCharMask = bundleCharMask
            self.initialsCharMask = initialsCharMask
            self.nameSortRank = nameSortRank
        }

        static func == (lhs: IndexedEntry, rhs: IndexedEntry) -> Bool {
            lhs.app == rhs.app && lhs.aliasRecords == rhs.aliasRecords
        }
    }

    private struct ScoredCandidate {
        let entryIndex: Int
        let matchedAliasIndex: Int?
        let matchTierRaw: Int
        let score: Int
        let nameSortRank: Int
    }

    private let entries: [IndexedEntry]

    public var appCount: Int { entries.count }

    public init(apps: [InstalledAppRecord], aliases: [LaunchAlias]) {
        let enabledAliases =
            aliases
            .filter(\.enabled)
            .sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }

        var aliasesByPath: [String: [IndexedAlias]] = [:]
        aliasesByPath.reserveCapacity(enabledAliases.count)
        for alias in enabledAliases {
            let normalizedPath = URL(fileURLWithPath: alias.targetPath).standardizedFileURL.path
            let lower = alias.alias.lowercased()
            aliasesByPath[normalizedPath, default: []].append(
                IndexedAlias(record: alias, lower: lower)
            )
        }

        var mergedAppsByPath: [String: InstalledAppRecord] = [:]
        mergedAppsByPath.reserveCapacity(apps.count + aliasesByPath.count)
        for app in apps {
            let normalizedPath = URL(fileURLWithPath: app.path).standardizedFileURL.path
            mergedAppsByPath[normalizedPath] = app
        }

        // Ensure manual/auto aliases pointing outside standard /Applications directories remain searchable.
        for (normalizedPath, aliasGroup) in aliasesByPath where mergedAppsByPath[normalizedPath] == nil {
            guard let first = aliasGroup.first else { continue }
            let url = URL(fileURLWithPath: normalizedPath)
            let fallbackName = url.deletingPathExtension().lastPathComponent
            mergedAppsByPath[normalizedPath] = InstalledAppRecord(
                name: fallbackName.isEmpty ? first.record.alias : fallbackName,
                path: first.record.targetPath,
                bundleID: first.record.bundleID,
                version: nil
            )
        }

        let sortedPairs = mergedAppsByPath.sorted { lhs, rhs in
            let lName = lhs.value.name.lowercased()
            let rName = rhs.value.name.lowercased()
            if lName != rName {
                return lName < rName
            }
            return lhs.key < rhs.key
        }

        var builtEntries: [IndexedEntry] = []
        builtEntries.reserveCapacity(sortedPairs.count)
        for (nameRank, pair) in sortedPairs.enumerated() {
            let (normalizedPath, app) = pair
            let entryAliases = aliasesByPath[normalizedPath] ?? []
            let words = QuickLaunchEngine.tokenizeAppNameWords(app.name)
            let initials = String(words.compactMap(\.first))
            let nameLower = app.name.lowercased()
            let bundleIDLower = app.bundleID?.lowercased() ?? ""
            builtEntries.append(
                IndexedEntry(
                    app: app,
                    nameLower: nameLower,
                    bundleIDLower: bundleIDLower,
                    words: words,
                    initials: initials,
                    aliases: entryAliases,
                    aliasRecords: entryAliases.map(\.record),
                    primaryAliasLower: entryAliases.first?.lower,
                    nameCharMask: Self.asciiLetterMask(for: nameLower),
                    bundleCharMask: Self.asciiLetterMask(for: bundleIDLower),
                    initialsCharMask: Self.asciiLetterMask(for: initials),
                    nameSortRank: nameRank
                )
            )
        }

        builtEntries.sort { lhs, rhs in
            if lhs.primaryAliasLower != nil && rhs.primaryAliasLower == nil {
                return true
            }
            if lhs.primaryAliasLower == nil && rhs.primaryAliasLower != nil {
                return false
            }
            if let lAlias = lhs.primaryAliasLower, let rAlias = rhs.primaryAliasLower, lAlias != rAlias {
                return lAlias < rAlias
            }
            if lhs.nameLower != rhs.nameLower {
                return lhs.nameLower < rhs.nameLower
            }
            return lhs.app.path < rhs.app.path
        }

        self.entries = builtEntries
    }

    /// Searches the pre-indexed inventory in memory:
    /// 1. Exact short alias (`exactAlias`)
    /// 2. Alias prefix (`aliasPrefix`)
    /// 3. App display-name prefix (`appNamePrefix`)
    /// 4. App initials or word prefix (`appNameInitials`)
    /// 5. App display-name / alias / bundleID substring (`appNameSubstring`)
    /// 6. Fuzzy subsequence on app display name (`appNameFuzzy`)
    public func search(query: String, limit: Int = 20) -> [QuickLaunchSearchItem] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return entries.prefix(limit).map { entry in
                QuickLaunchSearchItem(
                    app: entry.app,
                    matchedAlias: entry.aliasRecords.first,
                    aliases: entry.aliasRecords,
                    matchTier: .defaultOrder,
                    score: 0
                )
            }
        }

        let folded = trimmed.lowercased()
        let queryMask = Self.asciiLetterMask(for: folded)
        let queryCount = folded.utf8.count
        var candidates: [ScoredCandidate] = []
        candidates.reserveCapacity(min(entries.count, limit * 2))

        for index in entries.indices {
            if let match = Self.evaluate(
                entry: entries[index],
                entryIndex: index,
                foldedQuery: folded,
                queryMask: queryMask,
                queryCount: queryCount
            ) {
                candidates.append(match)
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.matchTierRaw != rhs.matchTierRaw {
                return lhs.matchTierRaw < rhs.matchTierRaw
            }
            if lhs.score != rhs.score {
                return lhs.score < rhs.score
            }
            return lhs.nameSortRank < rhs.nameSortRank
        }

        let resultCount = min(candidates.count, limit)
        var results: [QuickLaunchSearchItem] = []
        results.reserveCapacity(resultCount)
        for idx in 0..<resultCount {
            let candidate = candidates[idx]
            let entry = entries[candidate.entryIndex]
            let matchedAlias: LaunchAlias? =
                if let aliasIdx = candidate.matchedAliasIndex {
                    entry.aliasRecords[aliasIdx]
                } else {
                    entry.aliasRecords.first
                }
            let tier = QuickLaunchMatchTier(rawValue: candidate.matchTierRaw) ?? .defaultOrder
            results.append(
                QuickLaunchSearchItem(
                    app: entry.app,
                    matchedAlias: matchedAlias,
                    aliases: entry.aliasRecords,
                    matchTier: tier,
                    score: candidate.score
                )
            )
        }
        return results
    }

    private static func evaluate(
        entry: IndexedEntry,
        entryIndex: Int,
        foldedQuery: String,
        queryMask: UInt32,
        queryCount: Int
    ) -> ScoredCandidate? {
        // Tier 0 & Tier 1: Exact short alias or alias prefix match (always ranked highest).
        if !entry.aliases.isEmpty {
            var bestAliasPrefixIndex: Int?
            var bestAliasPrefixLen = Int.max
            for (aliasIdx, alias) in entry.aliases.enumerated() {
                if alias.lower == foldedQuery {
                    return ScoredCandidate(
                        entryIndex: entryIndex,
                        matchedAliasIndex: aliasIdx,
                        matchTierRaw: QuickLaunchMatchTier.exactAlias.rawValue,
                        score: alias.lower.utf8.count,
                        nameSortRank: entry.nameSortRank
                    )
                }
                if alias.lower.utf8.starts(with: foldedQuery.utf8), alias.lower.utf8.count < bestAliasPrefixLen {
                    bestAliasPrefixIndex = aliasIdx
                    bestAliasPrefixLen = alias.lower.utf8.count
                }
            }
            if let bestAliasPrefixIndex {
                return ScoredCandidate(
                    entryIndex: entryIndex,
                    matchedAliasIndex: bestAliasPrefixIndex,
                    matchTierRaw: QuickLaunchMatchTier.aliasPrefix.rawValue,
                    score: bestAliasPrefixLen - queryCount,
                    nameSortRank: entry.nameSortRank
                )
            }
        }

        let nameContainsAllQueryLetters = (entry.nameCharMask & queryMask) == queryMask

        // Tier 2: App display-name prefix match.
        if nameContainsAllQueryLetters && entry.nameLower.utf8.starts(with: foldedQuery.utf8) {
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: nil,
                matchTierRaw: QuickLaunchMatchTier.appNamePrefix.rawValue,
                score: entry.nameLower.utf8.count - queryCount,
                nameSortRank: entry.nameSortRank
            )
        }

        // Tier 3: App initials (CamelCase/word acronym) or word-prefix match.
        if (entry.initialsCharMask & queryMask) == queryMask
            && !entry.initials.isEmpty
            && entry.initials.utf8.starts(with: foldedQuery.utf8)
        {
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: nil,
                matchTierRaw: QuickLaunchMatchTier.appNameInitials.rawValue,
                score: entry.initials.utf8.count - queryCount,
                nameSortRank: entry.nameSortRank
            )
        }
        if nameContainsAllQueryLetters {
            for (wordIndex, word) in entry.words.enumerated() where word.utf8.starts(with: foldedQuery.utf8) {
                return ScoredCandidate(
                    entryIndex: entryIndex,
                    matchedAliasIndex: nil,
                    matchTierRaw: QuickLaunchMatchTier.appNameInitials.rawValue,
                    score: 10 + wordIndex * 10 + (word.utf8.count - queryCount),
                    nameSortRank: entry.nameSortRank
                )
            }
        }

        // Tier 4: Substring match on display name, alias, or bundle ID.
        if nameContainsAllQueryLetters, let range = entry.nameLower.range(of: foldedQuery, options: .literal) {
            let offset = entry.nameLower.utf8.distance(from: entry.nameLower.startIndex, to: range.lowerBound)
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: nil,
                matchTierRaw: QuickLaunchMatchTier.appNameSubstring.rawValue,
                score: offset,
                nameSortRank: entry.nameSortRank
            )
        }
        for (aliasIdx, alias) in entry.aliases.enumerated()
        where alias.lower.range(of: foldedQuery, options: .literal) != nil {
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: aliasIdx,
                matchTierRaw: QuickLaunchMatchTier.appNameSubstring.rawValue,
                score: 50 + alias.lower.utf8.count,
                nameSortRank: entry.nameSortRank
            )
        }
        if (entry.bundleCharMask & queryMask) == queryMask,
            !entry.bundleIDLower.isEmpty,
            entry.bundleIDLower.range(of: foldedQuery, options: .literal) != nil
        {
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: nil,
                matchTierRaw: QuickLaunchMatchTier.appNameSubstring.rawValue,
                score: 100 + entry.bundleIDLower.utf8.count,
                nameSortRank: entry.nameSortRank
            )
        }

        // Tier 5: Fuzzy ordered subsequence on display name (gated by O(1) character bitmask).
        if queryCount >= 2 && nameContainsAllQueryLetters,
            let gapPenalty = subsequenceGapScore(query: foldedQuery, target: entry.nameLower)
        {
            return ScoredCandidate(
                entryIndex: entryIndex,
                matchedAliasIndex: nil,
                matchTierRaw: QuickLaunchMatchTier.appNameFuzzy.rawValue,
                score: gapPenalty,
                nameSortRank: entry.nameSortRank
            )
        }

        return nil
    }

    private static func asciiLetterMask(for lowercased: String) -> UInt32 {
        var mask: UInt32 = 0
        for byte in lowercased.utf8 {
            if byte >= 97 && byte <= 122 {
                mask |= UInt32(1) << UInt32(byte - 97)
            } else if byte >= 48 && byte <= 53 {
                mask |= UInt32(1) << UInt32(26 + (byte - 48))
            }
        }
        return mask
    }

    private static func subsequenceGapScore(query: String, target: String) -> Int? {
        let targetUTF8 = target.utf8
        var targetIndex = targetUTF8.startIndex
        let targetEnd = targetUTF8.endIndex
        var gaps = 0
        var matchedFirst = false

        for queryByte in query.utf8 {
            var found = false
            while targetIndex < targetEnd {
                let candidate = targetUTF8[targetIndex]
                targetIndex = targetUTF8.index(after: targetIndex)
                if candidate == queryByte {
                    found = true
                    matchedFirst = true
                    break
                }
                if matchedFirst {
                    gaps += 1
                }
            }
            if !found {
                return nil
            }
        }
        return gaps
    }
}

// MARK: - Info.plist Safe Decodable Representation (Zero UnsafeMutablePointer)

private struct AppBundleInfoPlist: Decodable {
    let displayName: String?
    let bundleName: String?
    let bundleIdentifier: String?
    let shortVersionString: String?
    let bundleVersion: String?

    enum CodingKeys: String, CodingKey {
        case displayName = "CFBundleDisplayName"
        case bundleName = "CFBundleName"
        case bundleIdentifier = "CFBundleIdentifier"
        case shortVersionString = "CFBundleShortVersionString"
        case bundleVersion = "CFBundleVersion"
    }
}

// MARK: - QuickLaunchEngine

/// Headless L2 engine for `.app` bundle scanning, Cask-linked auto-alias lifecycle management,
/// collision-free short alias generation, and `< 5 ms` in-memory ranking for `QuickLauncher`.
public actor QuickLaunchEngine {
    /// Phase 0 locked guardrail (#7): Spotlight alias folder backend is permanently disabled.
    public static let enableSpotlightAliasBackend = false

    /// English 2-letter stop-words blocked from auto-generated short aliases.
    public static let englishStopWords: Set<String> = [
        "an", "as", "at", "be", "by", "do", "go", "he", "if", "in",
        "is", "it", "me", "my", "no", "of", "ok", "on", "or", "so",
        "to", "up", "us", "we",
    ]

    /// Common 2-4 letter POSIX utilities, shells, and developer CLI tools protected from shadowing.
    public static let reservedCLICommands: Set<String> = [
        // 2-letter POSIX & CLI commands
        "ar", "as", "bc", "bg", "cc", "cd", "cp", "dc", "dd", "df",
        "du", "ed", "ex", "fc", "fd", "fg", "go", "id", "jq", "ld",
        "ln", "lp", "ls", "m4", "mv", "nl", "nm", "od", "pr", "ps",
        "rg", "rm", "sh", "su", "tr", "ul", "uv", "vi", "wc", "xz",
        // 3-letter POSIX & CLI commands
        "ag", "awk", "bat", "bun", "cat", "cmp", "col", "cut", "dig", "dir",
        "env", "eza", "fmt", "ftp", "fzf", "gcc", "gdb", "gem", "gh", "git",
        "gpg", "jar", "ksh", "log", "lua", "man", "mvn", "nc", "nix", "npm",
        "npx", "nvm", "obj", "php", "pip", "pkg", "pod", "pop", "pwd", "rev",
        "rpm", "scp", "sed", "seq", "set", "ssh", "sum", "tar", "tee", "tex",
        "top", "tty", "vim", "who", "yes", "zip", "zsh",
        // Common 4-letter dev & shell commands
        "asdf", "brew", "code", "curl", "deno", "diff", "echo", "exit", "find",
        "grep", "head", "java", "kill", "less", "make", "mise", "more", "node",
        "open", "pnpm", "ruby", "rust", "sort", "sudo", "tail", "tmux", "uniq",
        "vfox", "wget", "yarn",
    ]

    /// Combined denylist enforced for auto-generated aliases and terminal function safety.
    public static let reservedAliases: Set<String> = englishStopWords.union(reservedCLICommands)

    public let paths: AppPaths
    public let stateStore: StateStore
    public let catalogStore: CatalogStore
    public let shellConfigStore: ShellConfigStore?

    private var scannedApps: [InstalledAppRecord] = []
    private var cachedIndex: QuickLaunchIndex = QuickLaunchIndex(apps: [], aliases: [])
    private var pendingShellSync = false

    /// Indicates whether a recent alias change has not yet been successfully flushed to `shell.zsh`.
    public var hasPendingShellSync: Bool { pendingShellSync }

    public init(
        paths: AppPaths = .live(),
        stateStore: StateStore,
        catalogStore: CatalogStore,
        shellConfigStore: ShellConfigStore? = nil
    ) {
        self.paths = paths
        self.stateStore = stateStore
        self.catalogStore = catalogStore
        self.shellConfigStore = shellConfigStore
    }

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

    private static func buildCandidateAliases(forAppName appName: String) -> [String] {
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

    private static func consonants(in word: String) -> [Character] {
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

    /// Refreshes both scanned `.app` bundles and `StateStore` launch aliases into the in-memory index.
    @discardableResult
    public func refreshIndex(rescanApplications: Bool = true) throws(RackError) -> QuickLaunchIndex {
        if rescanApplications {
            _ = scanInstalledApplications()
        }
        let aliases = try stateStore.listLaunchAliases(enabledOnly: false)
        let index = QuickLaunchIndex(apps: scannedApps, aliases: aliases)
        self.cachedIndex = index
        return index
    }

    /// Allows seeding pre-built app records and aliases into memory (useful for benchmarks & UI previews).
    public func loadIndex(apps: [InstalledAppRecord], aliases: [LaunchAlias]) {
        self.scannedApps = apps
        self.cachedIndex = QuickLaunchIndex(apps: apps, aliases: aliases)
    }

    /// Returns the current immutable `QuickLaunchIndex` snapshot.
    public func currentIndex() -> QuickLaunchIndex {
        cachedIndex
    }

    /// Performs fast in-memory ranked search over the cached `.app` and `LaunchAlias` index.
    public func search(query: String, limit: Int = 20) -> [QuickLaunchSearchItem] {
        cachedIndex.search(query: query, limit: limit)
    }

    // MARK: - 2. Cask Inventory Event Handling & Orphan Cleanup

    /// Starts an asynchronous listener on `RackEventBus` that processes `.caskInventoryChanged` events.
    public func startListening(
        to eventBus: RackEventBus,
        syncShellConfig: Bool = true
    ) -> Task<Void, Never> {
        Task {
            let stream = await eventBus.subscribe()
            for await event in stream {
                guard !Task.isCancelled else { break }
                if case let .caskInventoryChanged(payload) = event {
                    _ = try? await self.handleCaskInventoryChanged(payload, syncShellConfig: syncShellConfig)
                }
            }
        }
    }

    /// Reacts to `CaskInventoryChanged`:
    /// - Removes `.autoCask` aliases for uninstalled Casks (strictly preserving `.manual` aliases).
    /// - Generates or updates `.autoCask` aliases ONLY for Casks with `.app` artifacts (`appPaths`).
    /// - Syncs terminal functions via `ShellConfigStore` when enabled and changes occurred.
    @discardableResult
    public func handleCaskInventoryChanged(
        _ event: CaskInventoryChanged,
        syncShellConfig: Bool = true
    ) async throws(RackError) -> CaskAliasSyncSummary {
        var created: [LaunchAlias] = []
        var updated: [LaunchAlias] = []
        var removed: [LaunchAlias] = []
        var skippedNonAppTokens: [String] = []

        // 1. Prune `.autoCask` aliases for uninstalled Casks (strictly preserving `.manual`).
        for token in event.uninstalledTokens {
            let existingForToken = try stateStore.launchAliases(forCaskToken: token)
            let autoToRemove = existingForToken.filter { $0.origin == .autoCask }
            if !autoToRemove.isEmpty {
                try stateStore.deleteAutoCaskAliases(forCaskToken: token)
                removed.append(contentsOf: autoToRemove)
            }
        }

        // Reload remaining aliases so collision checks reflect the latest state (including all `.manual` aliases).
        var currentAliases = try stateStore.listLaunchAliases(enabledOnly: false)
        var takenAliasNames = Set(currentAliases.map { $0.alias.lowercased() })

        // 2. Process installed & upgraded Casks (only those with `.app` artifacts).
        var upsertTokens: [String] = []
        var seenTokens: Set<String> = []
        for token in event.installedTokens + event.upgradedTokens where seenTokens.insert(token).inserted {
            upsertTokens.append(token)
        }

        let timestamp = event.timestamp
        for token in upsertTokens {
            let existingAutoForToken = currentAliases.filter { $0.caskToken == token && $0.origin == .autoCask }

            guard let record = try catalogStore.installedRecord(kind: .cask, token: token) else {
                skippedNonAppTokens.append(token)
                continue
            }

            let appPaths = record.appPaths.filter { $0.lowercased().hasSuffix(".app") }
            guard !appPaths.isEmpty else {
                if !existingAutoForToken.isEmpty {
                    try stateStore.deleteAutoCaskAliases(forCaskToken: token)
                    removed.append(contentsOf: existingAutoForToken)
                    currentAliases.removeAll { $0.caskToken == token && $0.origin == .autoCask }
                }
                skippedNonAppTokens.append(token)
                continue
            }

            let resolvedApps = appPaths.map { rawPath in
                Self.readAppBundleRecord(at: URL(fileURLWithPath: rawPath).standardizedFileURL)
            }

            // Reconcile existing `.autoCask` aliases by stable identity:
            // (1) exact normalized targetPath -> (2) matching bundleID -> (3) single-app rename under same caskToken.
            var remainingExisting = existingAutoForToken
            var matchedPairs: [(existing: LaunchAlias, app: InstalledAppRecord)] = []
            var unmatchedApps: [InstalledAppRecord] = []

            for app in resolvedApps {
                if let matchIdx = remainingExisting.firstIndex(where: {
                    URL(fileURLWithPath: $0.targetPath).standardizedFileURL.path == app.path
                }) {
                    matchedPairs.append((remainingExisting.remove(at: matchIdx), app))
                } else {
                    unmatchedApps.append(app)
                }
            }

            var stillUnmatchedApps: [InstalledAppRecord] = []
            for app in unmatchedApps {
                if let bundleID = app.bundleID,
                    !bundleID.isEmpty,
                    let matchIdx = remainingExisting.firstIndex(where: { $0.bundleID == bundleID })
                {
                    matchedPairs.append((remainingExisting.remove(at: matchIdx), app))
                } else {
                    stillUnmatchedApps.append(app)
                }
            }

            if stillUnmatchedApps.count == 1 && remainingExisting.count == 1 {
                matchedPairs.append((remainingExisting.removeFirst(), stillUnmatchedApps.removeFirst()))
            }

            for pair in matchedPairs {
                let existing = pair.existing
                let appRecord = pair.app
                let refreshed = LaunchAlias(
                    id: existing.id,
                    alias: existing.alias,
                    targetPath: appRecord.path,
                    bundleID: appRecord.bundleID ?? existing.bundleID,
                    caskToken: token,
                    origin: .autoCask,
                    enabled: existing.enabled,
                    syncTerminalFunc: existing.syncTerminalFunc,
                    createdAt: existing.createdAt,
                    updatedAt: timestamp
                )
                try stateStore.upsertLaunchAlias(refreshed)
                updated.append(refreshed)
            }

            // Prune retired `.autoCask` aliases no longer present in the upgraded Cask (manual aliases untouched).
            for retired in remainingExisting {
                try stateStore.deleteLaunchAlias(id: retired.id)
                takenAliasNames.remove(retired.alias.lowercased())
                currentAliases.removeAll { $0.id == retired.id }
                removed.append(retired)
            }

            for appRecord in stillUnmatchedApps {
                guard
                    let suggested = Self.suggestAlias(
                        forAppName: appRecord.name,
                        existingAliases: takenAliasNames
                    )
                else {
                    continue
                }

                let newAlias = LaunchAlias(
                    alias: suggested,
                    targetPath: appRecord.path,
                    bundleID: appRecord.bundleID,
                    caskToken: token,
                    origin: .autoCask,
                    enabled: true,
                    syncTerminalFunc: true,
                    createdAt: timestamp,
                    updatedAt: timestamp
                )
                try stateStore.upsertLaunchAlias(newAlias)
                takenAliasNames.insert(suggested.lowercased())
                currentAliases.append(newAlias)
                created.append(newAlias)
            }
        }

        _ = try refreshIndex(rescanApplications: true)

        let hasChanges = !created.isEmpty || !updated.isEmpty || !removed.isEmpty
        if hasChanges {
            pendingShellSync = true
        }
        var shellSynced = false
        if (hasChanges || pendingShellSync) && syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: timestamp)
            pendingShellSync = false
            shellSynced = true
        }

        return CaskAliasSyncSummary(
            created: created,
            updated: updated,
            removed: removed,
            skippedNonAppTokens: skippedNonAppTokens,
            shellSynced: shellSynced
        )
    }

    /// Removes orphaned `.autoCask` aliases whose target `.app` or `Caskroom/<token>` no longer exists,
    /// strictly preserving all `.manual` aliases.
    @discardableResult
    public func pruneOrphanedAutoCaskAliases(
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> [LaunchAlias] {
        let autoAliases = try stateStore.listLaunchAliases(origin: .autoCask, enabledOnly: false)
        let fileManager = FileManager.default
        let caskroomExists = fileManager.fileExists(atPath: paths.homebrewCaskroomURL.path)
        var removed: [LaunchAlias] = []

        for alias in autoAliases {
            let appExists = fileManager.fileExists(atPath: alias.targetPath)
            var caskroomMissing = false
            if let token = alias.caskToken, caskroomExists {
                let tokenDir = paths.homebrewCaskroomURL.appendingPathComponent(token, isDirectory: true)
                if !fileManager.fileExists(atPath: tokenDir.path) {
                    caskroomMissing = true
                }
            }

            if !appExists || caskroomMissing {
                try stateStore.deleteLaunchAlias(id: alias.id)
                removed.append(alias)
            }
        }

        if !removed.isEmpty {
            pendingShellSync = true
            _ = try refreshIndex(rescanApplications: false)
        }

        if (!removed.isEmpty || pendingShellSync) && syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }

        return removed
    }

    // MARK: - 3. Manual Alias CRUD & Validation

    public func listAliases(origin: LaunchAliasOrigin? = nil, enabledOnly: Bool = false) throws(RackError)
        -> [LaunchAlias]
    {
        try stateStore.listLaunchAliases(origin: origin, enabledOnly: enabledOnly)
    }

    /// Validates a proposed alias name against format rules, POSIX/CLI denylist, and uniqueness.
    public func validateAlias(_ rawAlias: String, excludingID: String? = nil) throws(RackError) -> AliasValidationIssue?
    {
        let normalized = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return .empty
        }
        guard Self.isValidAliasFormat(normalized) else {
            return .invalidFormat
        }
        if Self.isReservedAlias(normalized) {
            return .reservedCommand(normalized)
        }
        if let existing = try stateStore.launchAlias(named: normalized), existing.id != excludingID {
            return .alreadyInUse(existingTargetPath: existing.targetPath)
        }
        return nil
    }

    @discardableResult
    public func createManualAlias(
        alias rawAlias: String,
        targetPath: String,
        bundleID: String? = nil,
        caskToken: String? = nil,
        syncTerminalFunc: Bool = true,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> LaunchAlias {
        let normalized = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try enforceValidAlias(normalized, excludingID: nil)

        let normalizedTarget = URL(fileURLWithPath: targetPath).standardizedFileURL
        let resolvedBundleID = bundleID ?? Self.readAppBundleRecord(at: normalizedTarget).bundleID

        let record = LaunchAlias(
            alias: normalized,
            targetPath: normalizedTarget.path,
            bundleID: resolvedBundleID,
            caskToken: caskToken,
            origin: .manual,
            enabled: true,
            syncTerminalFunc: syncTerminalFunc,
            createdAt: now,
            updatedAt: now
        )
        try stateStore.upsertLaunchAlias(record)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
        return record
    }

    @discardableResult
    public func updateAlias(
        id: String,
        newAlias: String? = nil,
        enabled: Bool? = nil,
        syncTerminalFunc: Bool? = nil,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> LaunchAlias {
        let all = try stateStore.listLaunchAliases(enabledOnly: false)
        guard let existing = all.first(where: { $0.id == id }) else {
            throw .databaseError(detail: "Launch alias '\(id)' not found.")
        }

        let resolvedAlias: String
        if let newAlias {
            let normalized = newAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            try enforceValidAlias(normalized, excludingID: id)
            resolvedAlias = normalized
        } else {
            resolvedAlias = existing.alias
        }

        let updated = LaunchAlias(
            id: existing.id,
            alias: resolvedAlias,
            targetPath: existing.targetPath,
            bundleID: existing.bundleID,
            caskToken: existing.caskToken,
            origin: existing.origin,
            enabled: enabled ?? existing.enabled,
            syncTerminalFunc: syncTerminalFunc ?? existing.syncTerminalFunc,
            createdAt: existing.createdAt,
            updatedAt: now
        )
        try stateStore.upsertLaunchAlias(updated)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
        return updated
    }

    public func deleteAlias(
        id: String,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) {
        try stateStore.deleteLaunchAlias(id: id)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
    }

    /// Retries syncing quick-launch Zsh functions to `$HOME/.config/cmdrack/shell.zsh` and clears
    /// `hasPendingShellSync` only when the write succeeds.
    @discardableResult
    public func retryPendingShellSync(now: Date = Date()) async throws(RackError) -> Bool {
        guard let shellConfigStore else {
            pendingShellSync = false
            return false
        }
        try await syncShellFunctions(using: shellConfigStore, now: now)
        pendingShellSync = false
        return true
    }

    // MARK: - Private Helpers

    private func enforceValidAlias(_ normalized: String, excludingID: String?) throws(RackError) {
        if let issue = try validateAlias(normalized, excludingID: excludingID) {
            switch issue {
            case .empty, .invalidFormat:
                throw .shellSyntaxInvalid(
                    stderr:
                        "Invalid quick-launch alias '\(normalized)'. Use 2-16 lowercase letters, digits, '-', or '_' starting with a letter."
                )
            case let .reservedCommand(cmd):
                throw .shellSyntaxInvalid(
                    stderr: "Alias '\(cmd)' conflicts with a reserved POSIX/CLI command or stop-word."
                )
            case let .alreadyInUse(existingPath):
                throw .shellSyntaxInvalid(
                    stderr: "Alias '\(normalized)' is already assigned to \(existingPath)."
                )
            }
        }
    }

    private func syncShellFunctions(using store: ShellConfigStore, now: Date) async throws(RackError) {
        _ = try await store.syncManagedShell(from: stateStore, now: now)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

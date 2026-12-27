import Foundation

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

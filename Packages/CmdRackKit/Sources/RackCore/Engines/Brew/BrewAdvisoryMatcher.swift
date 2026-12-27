import Foundation

public enum BrewAdvisoryVerdict: String, Sendable, Equatable {
    case affected
    case fixed
    case notApplicable = "not_applicable"
    case uncomparable
    case unverifiedCommitRange = "unverified_commit_range"
}

public struct BrewAdvisoryMatch: Sendable, Equatable {
    public let formulaName: String
    public let vulnID: String
    public let verdict: BrewAdvisoryVerdict
    public let fixedIn: String?
    public let summary: String?
    public let severity: String?
    public let fixKind: String?
    public let identifiers: [String]
    public let identityIdentifiers: [String]

    public init(
        formulaName: String, vulnID: String, verdict: BrewAdvisoryVerdict, fixedIn: String? = nil,
        summary: String? = nil, severity: String? = nil, fixKind: String? = nil, identifiers: [String],
        identityIdentifiers: [String]? = nil
    ) {
        self.formulaName = formulaName
        self.vulnID = vulnID
        self.verdict = verdict
        self.fixedIn = fixedIn
        self.summary = summary
        self.severity = severity
        self.fixKind = fixKind
        self.identifiers = identifiers
        self.identityIdentifiers = identityIdentifiers ?? identifiers
    }
}

/// Layer 1 offline OSV interval matcher against `brew_advisories` (`< 5 ms`).
/// Handles Homebrew `_<revision>` backported fixes and emits `[id, *aliases, *upstream]`
/// for authoritative deduplication over Layer 2 OSV matches.
public struct BrewAdvisoryMatcher: Sendable {
    struct EvaluationResult: Sendable, Equatable {
        let verdict: BrewAdvisoryVerdict
        let fixedIn: String?
        let fixKind: String?
    }

    private struct Interval {
        let lower: String?
        let upper: String?
        let upperInclusive: Bool
        let fix: String?
    }

    private let advisoryRepo: BrewAdvisoryRepo

    public init(advisoryRepo: BrewAdvisoryRepo) {
        self.advisoryRepo = advisoryRepo
    }

    public func match(formulaName: String, installedVersion: String) throws(RackError) -> [BrewAdvisoryMatch] {
        let records = try advisoryRepo.advisories(forFormula: formulaName)
        var results: [BrewAdvisoryMatch] = []
        results.reserveCapacity(records.count)
        for record in records {
            guard let data = record.payloadJSON.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            let evaluation = Self.evaluateOSVObject(
                object, ecosystem: "Homebrew", packageName: formulaName, installedVersion: installedVersion
            )
            let vulnID = (object["id"] as? String) ?? record.vulnID
            let identityIDs = Self.collectIdentifiers(from: object, fallbackID: vulnID, includeUpstream: false)
            let dedupIDs = Self.collectIdentifiers(from: object, fallbackID: vulnID, includeUpstream: true)
            results.append(
                BrewAdvisoryMatch(
                    formulaName: formulaName,
                    vulnID: vulnID,
                    verdict: evaluation.verdict,
                    fixedIn: evaluation.fixedIn,
                    summary: object["summary"] as? String,
                    severity: Self.extractSeverity(from: object),
                    fixKind: evaluation.fixKind,
                    identifiers: dedupIDs,
                    identityIdentifiers: identityIDs
                )
            )
        }
        return results
    }

    static func evaluateOSVObject(
        _ object: [String: Any],
        ecosystem: String?,
        packageName: String?,
        installedVersion: String
    ) -> EvaluationResult {
        let target = normalizeVersion(installedVersion)
        let affectedEntries = matchingAffectedEntries(
            in: object["affected"] as? [[String: Any]] ?? [], ecosystem: ecosystem, packageName: packageName
        )
        guard !affectedEntries.isEmpty else {
            return EvaluationResult(verdict: .uncomparable, fixedIn: nil, fixKind: nil)
        }

        let fixKind =
            affectedEntries.compactMap { ($0["ecosystem_specific"] as? [String: Any])?["fix"] as? String }.first
        var checkedComparable = false
        var sawGitOnly = false
        var pastTerminals: [(upper: String, fix: String?)] = []

        for entry in affectedEntries {
            for range in entry["ranges"] as? [[String: Any]] ?? [] {
                if let repo = range["repo"] as? String, !repo.isEmpty,
                    let packageName, ecosystem?.caseInsensitiveCompare("GIT") == .orderedSame,
                    normalizeRepoURL(repo) != normalizeRepoURL(packageName)
                {
                    continue
                }
                let rangeType = (range["type"] as? String)?.uppercased() ?? ""
                if rangeType == "GIT" {
                    sawGitOnly = true
                    continue
                }
                let events = range["events"] as? [[String: Any]] ?? []
                for interval in buildIntervals(from: events) {
                    checkedComparable = true
                    if isInside(target: target, interval: interval) {
                        return EvaluationResult(verdict: .affected, fixedIn: interval.fix, fixKind: fixKind)
                    }
                    guard let upper = interval.upper else { continue }
                    let cmp = compareVersions(target, upper)
                    let isPast = interval.upperInclusive ? cmp == .orderedDescending : cmp != .orderedAscending
                    if isPast { pastTerminals.append((upper: upper, fix: interval.fix)) }
                }
            }
            if let versions = entry["versions"] as? [Any], !versions.isEmpty {
                checkedComparable = true
                if versions.contains(where: { compareVersions(target, normalizeVersion("\($0)")) == .orderedSame }) {
                    return EvaluationResult(verdict: .affected, fixedIn: nil, fixKind: fixKind)
                }
            }
        }

        guard checkedComparable else {
            return EvaluationResult(
                verdict: sawGitOnly ? .unverifiedCommitRange : .uncomparable, fixedIn: nil, fixKind: fixKind
            )
        }
        guard
            let latest = pastTerminals.max(by: { lhs, rhs in
                let cmp = compareVersions(lhs.upper, rhs.upper)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.fix == nil ? 1 : 0) < (rhs.fix == nil ? 1 : 0)
            })
        else {
            return EvaluationResult(
                verdict: sawGitOnly ? .unverifiedCommitRange : .notApplicable, fixedIn: nil, fixKind: fixKind
            )
        }
        let shadowed = pastTerminals.contains {
            $0.fix == nil && compareVersions(latest.upper, $0.upper) == .orderedSame
        }
        return EvaluationResult(verdict: .fixed, fixedIn: shadowed ? nil : latest.fix, fixKind: fixKind)
    }

    static func collectIdentifiers(
        from object: [String: Any], fallbackID: String, includeUpstream: Bool = true
    ) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        func append(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            let key = trimmed.uppercased()
            if seen.insert(key).inserted { result.append(trimmed) }
        }
        append((object["id"] as? String) ?? fallbackID)
        for alias in (object["aliases"] as? [String]) ?? [] { append(alias) }
        if includeUpstream {
            for upstream in (object["upstream"] as? [String]) ?? [] { append(upstream) }
        }
        return result
    }

    static func extractSeverity(from object: [String: Any]) -> String? {
        if let dbSeverity = (object["database_specific"] as? [String: Any])?["severity"] as? String,
            !dbSeverity.isEmpty
        {
            return dbSeverity.uppercased()
        }
        for entry in (object["affected"] as? [[String: Any]]) ?? [] {
            if let eco = (entry["ecosystem_specific"] as? [String: Any])?["severity"] as? String, !eco.isEmpty {
                return eco.uppercased()
            }
            if let db = (entry["database_specific"] as? [String: Any])?["severity"] as? String, !db.isEmpty {
                return db.uppercased()
            }
        }
        return nil
    }

    /// Compares Homebrew versions honoring base version AND `_<revision>` backport suffixes.
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = BrewVersionComparator.parse(normalizeVersion(lhs))
        let right = BrewVersionComparator.parse(normalizeVersion(rhs))
        let baseCmp = BrewVersionComparator.compareBaseVersions(left.base, right.base)
        if baseCmp != .orderedSame { return baseCmp }
        if left.revision == right.revision { return .orderedSame }
        return left.revision < right.revision ? .orderedAscending : .orderedDescending
    }

    private static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1, trimmed.first == "v" || trimmed.first == "V" else { return trimmed }
        let second = trimmed[trimmed.index(after: trimmed.startIndex)]
        if second == "v" || second == "V" { return trimmed }
        return String(trimmed.dropFirst())
    }

    private static func normalizeRepoURL(_ raw: String) -> String {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalized.hasSuffix("/") { normalized.removeLast() }
        if normalized.hasSuffix(".git") { normalized = String(normalized.dropLast(4)) }
        while normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    private static func matchingAffectedEntries(
        in entries: [[String: Any]], ecosystem: String?, packageName: String?
    ) -> [[String: Any]] {
        guard let ecosystem else { return entries }
        let isGit = ecosystem.caseInsensitiveCompare("GIT") == .orderedSame
        return entries.filter { entry in
            if let pkg = entry["package"] as? [String: Any] {
                let entryEco = (pkg["ecosystem"] as? String) ?? ""
                guard entryEco.caseInsensitiveCompare(ecosystem) == .orderedSame else { return false }
                guard let packageName, let entryName = pkg["name"] as? String else { return true }
                if isGit {
                    return normalizeRepoURL(entryName) == normalizeRepoURL(packageName)
                }
                return entryName.caseInsensitiveCompare(packageName) == .orderedSame
            }
            // When `package` is absent, match `ranges[].repo` strictly.
            guard let packageName, isGit else { return false }
            let normalizedTarget = normalizeRepoURL(packageName)
            let ranges = entry["ranges"] as? [[String: Any]] ?? []
            return ranges.contains { range in
                guard let repo = range["repo"] as? String, !repo.isEmpty else { return false }
                return normalizeRepoURL(repo) == normalizedTarget
            }
        }
    }

    private static func buildIntervals(from events: [[String: Any]]) -> [Interval] {
        guard !events.isEmpty else { return [] }
        var intervals: [Interval] = []
        var lower: String?
        var hasOpenLower = false
        for event in events {
            if let intro = event["introduced"] {
                if hasOpenLower {
                    intervals.append(Interval(lower: lower, upper: nil, upperInclusive: false, fix: nil))
                }
                let normalized = normalizeVersion("\(intro)")
                lower = normalized == "0" ? nil : normalized
                hasOpenLower = true
            } else if let fixed = event["fixed"] {
                let normalized = normalizeVersion("\(fixed)")
                intervals.append(Interval(lower: lower, upper: normalized, upperInclusive: false, fix: normalized))
                lower = nil
                hasOpenLower = false
            } else if let last = event["last_affected"] {
                intervals.append(
                    Interval(lower: lower, upper: normalizeVersion("\(last)"), upperInclusive: true, fix: nil)
                )
                lower = nil
                hasOpenLower = false
            } else if let limit = event["limit"] {
                let raw = "\(limit)"
                let upper = raw == "*" ? nil : normalizeVersion(raw)
                intervals.append(Interval(lower: lower, upper: upper, upperInclusive: false, fix: nil))
                lower = nil
                hasOpenLower = false
            }
        }
        if hasOpenLower {
            intervals.append(Interval(lower: lower, upper: nil, upperInclusive: false, fix: nil))
        }
        return intervals
    }

    private static func isInside(target: String, interval: Interval) -> Bool {
        let above = interval.lower.map { compareVersions(target, $0) != .orderedAscending } ?? true
        guard let upper = interval.upper else { return above }
        let cmp = compareVersions(target, upper)
        let below = interval.upperInclusive ? cmp != .orderedDescending : cmp == .orderedAscending
        return above && below
    }
}

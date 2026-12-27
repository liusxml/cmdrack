import Foundation

/// Homebrew 7.x `internal/packages.<tag>.jws.json` and `advisories.json` entry decoder.
/// Expands all 4 Homebrew placeholders and normalizes Ruby `:symbol` keys/tokens.
enum BrewPackagesPayloadDecoder {
    struct PlaceholderContext: Sendable {
        let homebrewPrefix: String
        let homebrewCellar: String
        let homeDir: String
        let appDir: String

        init(paths: AppPaths) {
            self.homebrewPrefix = Self.trimSlash(paths.homebrewPrefixURL.path)
            self.homebrewCellar = Self.trimSlash(paths.homebrewCellarURL.path)
            self.homeDir = Self.trimSlash(paths.homeDirectoryURL.path)
            self.appDir = Self.trimSlash(paths.homebrewCaskAppDirURL.path)
        }

        func expand(_ raw: String) -> String {
            guard raw.contains("$") else { return raw }
            return raw.replacingOccurrences(of: "$HOMEBREW_PREFIX", with: homebrewPrefix)
                .replacingOccurrences(of: "$HOMEBREW_CELLAR", with: homebrewCellar)
                .replacingOccurrences(of: "/$HOME", with: homeDir)
                .replacingOccurrences(of: "$APPDIR", with: appDir)
        }

        private static func trimSlash(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
    }

    struct PayloadMetadata: Sendable {
        let aliasesByFormula: [String: [String]]
        let renamesByFormula: [String: [String]]
        let renamesByCask: [String: [String]]
        let formulaTapGitHead: String?
        let caskTapGitHead: String?
    }

    struct DecodeContext: Sendable {
        let metadata: PayloadMetadata
        let expander: PlaceholderContext
        let todayUTC: String
    }

    struct DecodedEntry: Sendable {
        let catalog: BrewCatalogRecord
        let detail: BrewCatalogDetailRecord
        let executables: [BrewExecutableRecord]
    }

    static func decodeMetadata(from data: Data, ranges: [String: Range<Int>]) throws(RackError) -> PayloadMetadata {
        let src = "packages.jws.json"
        return PayloadMetadata(
            aliasesByFormula: try invertStringMap(data: data, range: ranges["formula_aliases"], source: src),
            renamesByFormula: try invertStringMap(data: data, range: ranges["formula_renames"], source: src),
            renamesByCask: try invertStringMap(data: data, range: ranges["cask_renames"], source: src),
            formulaTapGitHead: try decodeOptionalString(data: data, range: ranges["formula_tap_git_head"], source: src),
            caskTapGitHead: try decodeOptionalString(data: data, range: ranges["cask_tap_git_head"], source: src)
        )
    }

    static func decodeFormulaEntry(
        token: String,
        valueData: Data,
        context: DecodeContext
    ) throws(RackError) -> DecodedEntry {
        let metadata = context.metadata
        let expander = context.expander
        let todayUTC = context.todayUTC
        guard let dict = try parseObjectDict(valueData, source: "packages.jws.json") else {
            throw .jsonDecodeFailed(source: "packages.jws.json", detail: "Formula '\(token)' is not an object.")
        }
        let serviceKeys = ["service_args", "service_name_args", "service_run_args", "service_run_kwargs", "service"]
        let tap = BrewPackageID.normalizeTap(dict["tap_string"] as? String, for: .formula)
        let aliases = mergeTokens(stringArray(dict["aliases"]), metadata.aliasesByFormula[token] ?? [])
        let oldnames = mergeTokens(stringArray(dict["oldnames"]), metadata.renamesByFormula[token] ?? [])
        let record = BrewCatalogRecord(
            kind: .formula, token: token, fullName: token, displayName: token,
            aliasesText: aliases.joined(separator: " "), oldnamesText: oldnames.joined(separator: " "),
            desc: (dict["desc"] as? String).map { expander.expand($0) } ?? "",
            version: normalizedScalar(dict["stable_version"], expander: expander) ?? "",
            versionScheme: (dict["version_scheme"] as? NSNumber)?.intValue ?? 0,
            revision: (dict["revision"] as? NSNumber)?.intValue ?? 0,
            tap: tap, runtimeOwner: RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: token),
            hasPkgArtifact: false, hasService: serviceKeys.contains { isPresent(dict[$0]) },
            kegOnly: isPresent(dict["keg_only_args"]) || (dict["keg_only"] as? Bool == true), autoUpdates: false,
            deprecated: isLifecycleActive(raw: dict["deprecate_args"], flag: dict["deprecated"], todayUTC: todayUTC),
            disabled: isLifecycleActive(raw: dict["disable_args"], flag: dict["disabled"], todayUTC: todayUTC)
        )
        let (runtimeDeps, buildDeps) = splitFormulaDependencies(dict["stable_dependencies"], expander: expander)
        var serviceMeta: [String: Any] = [:]
        for key in serviceKeys where isPresent(dict[key]) {
            serviceMeta[key] = normalizeValue(dict[key] as Any, expander: expander)
        }
        var urls: [String: Any] = [:]
        if let v = dict["stable_url_args"], !(v is NSNull) { urls["stable"] = normalizeValue(v, expander: expander) }
        if let v = dict["head_url_args"], !(v is NSNull) { urls["head"] = normalizeValue(v, expander: expander) }
        let detail = BrewCatalogDetailRecord(
            id: record.id, homepage: (dict["homepage"] as? String).map { expander.expand($0) },
            license: normalizedScalar(dict["license"], expander: expander),
            caveats: (dict["caveats"] as? String).map { expander.expand($0) },
            kegOnlyReasonJSON: encodeNormalizedJSON(dict["keg_only_args"], expander: expander),
            dependenciesJSON: runtimeDeps.isEmpty ? nil : encodeCompactJSON(runtimeDeps),
            buildDependenciesJSON: buildDeps.isEmpty ? nil : encodeCompactJSON(buildDeps),
            conflictsJSON: encodeNormalizedJSON(dict["conflicts"], expander: expander),
            urlsJSON: urls.isEmpty ? nil : encodeCompactJSON(urls),
            patchesResolvesJSON: encodeNormalizedJSON(dict["stable_patches"], expander: expander),
            tapGitHead: metadata.formulaTapGitHead, rubySourcePath: dict["ruby_source_path"] as? String,
            rubySourceSHA256: extractRubySHA256(dict["ruby_source_checksum"]),
            serviceMetaJSON: serviceMeta.isEmpty ? nil : encodeCompactJSON(serviceMeta), caskArtifactsJSON: nil
        )
        let executables = stringArray(dict["executables"]).compactMap { name -> BrewExecutableRecord? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : BrewExecutableRecord(executable: trimmed, formulaToken: token)
        }
        return DecodedEntry(catalog: record, detail: detail, executables: executables)
    }

    static func decodeCaskEntry(
        token: String,
        valueData: Data,
        context: DecodeContext
    ) throws(RackError) -> DecodedEntry {
        let metadata = context.metadata
        let expander = context.expander
        let todayUTC = context.todayUTC
        guard let dict = try parseObjectDict(valueData, source: "packages.jws.json") else {
            throw .jsonDecodeFailed(source: "packages.jws.json", detail: "Cask '\(token)' is not an object.")
        }
        let tap = BrewPackageID.normalizeTap(dict["tap_string"] as? String, for: .cask)
        let names = stringArray(dict["names"]).map { expander.expand($0) }
        let rawArtifacts = dict["raw_artifacts"] as? [Any]
        let hasPkgArtifact =
            rawArtifacts?.contains { entry in
                guard let pair = entry as? [Any], let tag = pair.first as? String else { return false }
                return normalizeSymbolString(tag) == "pkg"
            } ?? false
        let record = BrewCatalogRecord(
            kind: .cask, token: token, fullName: token, displayName: names.first ?? token,
            aliasesText: names.joined(separator: " "),
            oldnamesText: mergeTokens([], metadata.renamesByCask[token] ?? []).joined(separator: " "),
            desc: (dict["desc"] as? String).map { expander.expand($0) } ?? "",
            version: normalizedScalar(dict["version"], expander: expander) ?? "",
            versionScheme: 0, revision: 0, tap: tap, runtimeOwner: nil,
            hasPkgArtifact: hasPkgArtifact, hasService: false, kegOnly: false,
            autoUpdates: (dict["auto_updates"] as? Bool) ?? false,
            deprecated: isLifecycleActive(raw: dict["deprecate_args"], flag: dict["deprecated"], todayUTC: todayUTC),
            disabled: isLifecycleActive(raw: dict["disable_args"], flag: dict["disabled"], todayUTC: todayUTC)
        )
        var urls: [String: Any] = [:]
        if let v = dict["url_args"], !(v is NSNull) { urls["url"] = normalizeValue(v, expander: expander) }
        if let v = dict["url_kwargs"], !(v is NSNull) { urls["kwargs"] = normalizeValue(v, expander: expander) }
        if let v = dict["sha256"], !(v is NSNull) { urls["sha256"] = normalizeValue(v, expander: expander) }
        let detail = BrewCatalogDetailRecord(
            id: record.id, homepage: (dict["homepage"] as? String).map { expander.expand($0) },
            license: nil, caveats: (dict["raw_caveats"] as? String).map { expander.expand($0) },
            kegOnlyReasonJSON: nil, dependenciesJSON: encodeNormalizedJSON(dict["depends_on_args"], expander: expander),
            buildDependenciesJSON: nil,
            conflictsJSON: encodeNormalizedJSON(dict["conflicts_with_args"], expander: expander),
            urlsJSON: urls.isEmpty ? nil : encodeCompactJSON(urls), patchesResolvesJSON: nil,
            tapGitHead: metadata.caskTapGitHead, rubySourcePath: dict["ruby_source_path"] as? String,
            rubySourceSHA256: extractRubySHA256(dict["ruby_source_checksum"]),
            serviceMetaJSON: nil, caskArtifactsJSON: encodeNormalizedJSON(rawArtifacts, expander: expander)
        )
        return DecodedEntry(catalog: record, detail: detail, executables: [])
    }

    static func decodeAdvisories(from data: Data) throws(RackError) -> [BrewAdvisoryRecord] {
        guard let root = try parseObjectDict(data, source: "advisories.json"),
            let advisories = root["advisories"] as? [String: Any]
        else {
            throw .jsonDecodeFailed(
                source: "advisories.json", detail: "Expected top-level JSON object with an 'advisories' object."
            )
        }
        var records: [BrewAdvisoryRecord] = []
        for (formulaName, rawList) in advisories {
            guard let items = rawList as? [Any] else { continue }
            for item in items {
                guard let obj = item as? [String: Any], let vulnID = obj["id"] as? String, !vulnID.isEmpty,
                    let payloadJSON = encodeCompactJSON(obj)
                else { continue }
                records.append(BrewAdvisoryRecord(formulaName: formulaName, vulnID: vulnID, payloadJSON: payloadJSON))
            }
        }
        return records.sorted { ($0.formulaName, $0.vulnID) < ($1.formulaName, $1.vulnID) }
    }

    static func utcDateString(for date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(secondsFromGMT: 0) ?? .gmt, from: date)
        let m = c.month ?? 1
        let d = c.day ?? 1
        return "\(c.year ?? 1970)-\(m < 10 ? "0\(m)" : "\(m)")-\(d < 10 ? "0\(d)" : "\(d)")"
    }

    static func normalizeSymbolKey(_ key: String) -> String {
        key.count > 1 && key.hasPrefix(":") ? String(key.dropFirst()) : key
    }

    static func normalizeSymbolString(_ value: String) -> String {
        guard value.count > 1, value.hasPrefix(":") else { return value }
        let scalars = value.unicodeScalars.dropFirst()
        guard let first = scalars.first, isSymbolStart(first) else { return value }
        return scalars.allSatisfy(isSymbolBody) ? String(value.dropFirst()) : value
    }

    private static func normalizeValue(_ value: Any, expander: PlaceholderContext) -> Any {
        if let string = value as? String { return expander.expand(normalizeSymbolString(string)) }
        if let array = value as? [Any] { return array.map { normalizeValue($0, expander: expander) } }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[normalizeSymbolKey(k)] = normalizeValue(v, expander: expander) }
            return out
        }
        return value
    }

    private static func splitFormulaDependencies(_ raw: Any?, expander: PlaceholderContext) -> ([Any], [Any]) {
        guard let items = raw as? [Any] else { return ([], []) }
        var runtime: [Any] = []
        var build: [Any] = []
        for item in items {
            let normalized = normalizeValue(item, expander: expander)
            if let dict = normalized as? [String: Any], dict.values.contains(where: isBuildTag) {
                build.append(normalized)
            } else {
                runtime.append(normalized)
            }
        }
        return (runtime, build)
    }

    private static func isBuildTag(_ value: Any) -> Bool {
        if let tag = value as? String { return tag == "build" }
        return (value as? [String])?.contains("build") ?? false
    }

    private static func isLifecycleActive(raw: Any?, flag: Any?, todayUTC: String) -> Bool {
        if (flag as? Bool) == true { return true }
        guard let dict = raw as? [String: Any], !dict.isEmpty else { return false }
        let dateValue = (dict[":date"] as? String) ?? (dict["date"] as? String)
        guard let dateValue, !dateValue.isEmpty else { return true }
        return dateValue <= todayUTC
    }

    private static func extractRubySHA256(_ raw: Any?) -> String? {
        if let hex = raw as? String, !hex.isEmpty { return hex }
        guard let dict = raw as? [String: Any] else { return nil }
        return (dict[":sha256"] as? String) ?? (dict["sha256"] as? String)
    }

    private static func normalizedScalar(_ raw: Any?, expander: PlaceholderContext) -> String? {
        (raw as? String).map { expander.expand(normalizeSymbolString($0)) }
    }

    private static func isPresent(_ raw: Any?) -> Bool {
        guard let raw else { return false }
        return !(raw is NSNull)
    }

    private static func stringArray(_ raw: Any?) -> [String] {
        (raw as? [Any])?.compactMap { $0 as? String } ?? []
    }

    private static func mergeTokens(_ first: [String], _ second: [String]) -> [String] {
        var seen = Set<String>()
        return (first + second).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func invertStringMap(data: Data, range: Range<Int>?, source: String) throws(RackError) -> [String:
        [String]]
    {
        guard let range, let map = try parseObjectDict(BrewJSONByteScanner.slice(data, range: range), source: source)
        else { return [:] }
        var inverted: [String: [String]] = [:]
        for (srcKey, rawTarget) in map {
            if let target = rawTarget as? String, !target.isEmpty { inverted[target, default: []].append(srcKey) }
        }
        return inverted.mapValues { $0.sorted() }
    }

    private static func decodeOptionalString(data: Data, range: Range<Int>?, source: String) throws(RackError)
        -> String?
    {
        guard let range, BrewJSONByteScanner.slice(data, range: range).first == 0x22 else { return nil }
        let (bytes, _) = try BrewJSONByteScanner.readUnescapedString(
            in: data, base: data.startIndex, from: range.lowerBound, end: range.upperBound, source: source
        )
        return String(data: bytes, encoding: .utf8)
    }

    private static func parseObjectDict(_ data: Data, source: String) throws(RackError) -> [String: Any]? {
        do {
            return try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
    }

    private static func encodeNormalizedJSON(_ raw: Any?, expander: PlaceholderContext) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        return encodeCompactJSON(normalizeValue(raw, expander: expander))
    }

    private static func encodeCompactJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
            let encoded = try? JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: encoded, encoding: .utf8)
    }

    private static func isSymbolStart(_ s: UnicodeScalar) -> Bool {
        (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A) || s == "_"
    }

    private static func isSymbolBody(_ s: UnicodeScalar) -> Bool {
        isSymbolStart(s) || (s.value >= 0x30 && s.value <= 0x39) || s == "+" || s == "-"
    }
}

import Foundation

extension BrewReceiptScanner {
    func listSafeSubdirectories(at dirURL: URL, skipped: inout [String]) -> [URL] {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        var dirs: [URL] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasSuffix(".upgrading") {
                skipped.append(entry.path)
                continue
            }
            let status = UnsafeDarwinBridge.inspectPath(entry.path)
            if !status.exists { continue }
            if status.isSymlink {
                skipped.append(entry.path)
                continue
            }
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { dirs.append(entry) }
        }
        return dirs
    }

    func readPinnedMap(at dirURL: URL) -> [String: String?] {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else { return [:] }
        var map: [String: String?] = [:]
        for entry in entries {
            let key = entry.lastPathComponent.lowercased()
            let status = UnsafeDarwinBridge.inspectPath(entry.path)
            if status.isSymlink, let dest = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: entry.path) {
                map[key] = URL(fileURLWithPath: dest).lastPathComponent
            } else if status.exists {
                map[key] = nil
            }
        }
        return map
    }

    func decodeIfRegular<T: Decodable>(_ type: T.Type, at url: URL, decoder: JSONDecoder) -> T? {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists, !status.isSymlink, let data = try? BrewSecureFileReader.readDataNoFollow(at: url) else {
            return nil
        }
        return try? decoder.decode(T.self, from: data)
    }

    static func possibleNames(for record: BrewCatalogRecord) -> [String] {
        var names: [String] = [record.token.lowercased(), "\(record.tap)/\(record.token.lowercased())"]
        for raw in [record.aliasesText, record.oldnamesText] {
            for part in raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
                let lowered = String(part).lowercased()
                if !lowered.isEmpty { names.append(lowered) }
            }
        }
        return names
    }

    static func normalizeDependencyToken(_ raw: String, aliasMap: [String: String]) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let mapped = aliasMap[lowered] { return mapped }
        if let bare = lowered.split(separator: "/").last.map(String.init), let mapped = aliasMap[bare] { return mapped }
        return lowered
    }

    static func deduplicateSorted(_ edges: [InstalledDepEdge]) -> [InstalledDepEdge] {
        Array(Set(edges)).sorted {
            if $0.parentID != $1.parentID { return $0.parentID < $1.parentID }
            if $0.depKind.rawValue != $1.depKind.rawValue { return $0.depKind.rawValue < $1.depKind.rawValue }
            return $0.depToken < $1.depToken
        }
    }

    static func resolveAppDir(config: CaskMetadataConfigDTO?, paths: AppPaths) -> URL {
        resolveAppDir(configAppDir: config?.resolvedAppDir, paths: paths)
    }

    static func resolveAppDir(configAppDir: String?, paths: AppPaths) -> URL {
        if let configAppDir = nonEmpty(configAppDir) {
            return AppPaths.expandTilde(configAppDir, homeDirectoryURL: paths.homeDirectoryURL)
        }
        return paths.homebrewCaskAppDirURL
    }

    static func isNewerVersionName(_ candidate: String, than existing: String) -> Bool {
        let lhs = BrewVersionComparator.parse(candidate)
        let rhs = BrewVersionComparator.parse(existing)
        let baseCmp = BrewVersionComparator.compareBaseVersions(lhs.base, rhs.base)
        if baseCmp != .orderedSame { return baseCmp == .orderedDescending }
        if lhs.revision != rhs.revision { return lhs.revision > rhs.revision }
        return candidate > existing
    }

    static func extractAppPaths(
        receiptArtifacts: [CaskArtifactEntryDTO]?,
        metadataApps: [String],
        appDir: URL
    ) -> [String] {
        var names = metadataApps
        for artifact in receiptArtifacts ?? [] { names.append(contentsOf: artifact.appNames) }
        var seen: Set<String> = []
        var paths: [String] = []
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.hasSuffix(".app") else { continue }
            let resolved: String
            if trimmed.hasPrefix("/") {
                resolved = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL.path
            } else {
                let bundleName = URL(fileURLWithPath: trimmed).lastPathComponent
                guard bundleName.hasSuffix(".app"), bundleName != ".app" else { continue }
                resolved = appDir.appendingPathComponent(bundleName, isDirectory: true).path
            }
            if seen.insert(resolved).inserted { paths.append(resolved) }
        }
        return paths
    }

    static func mergeUnique(_ lhs: [String], _ rhs: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in lhs + rhs {
            let lowered = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowered.isEmpty && seen.insert(lowered).inserted { out.append(lowered) }
        }
        return out
    }

    static func nonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

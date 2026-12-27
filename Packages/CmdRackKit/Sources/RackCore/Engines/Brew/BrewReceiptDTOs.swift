import Foundation

struct FormulaReceiptDTO: Decodable, Sendable {
    struct Dependency: Decodable, Sendable {
        let fullName: String?
        let declaredDirectly: Bool?

        enum CodingKeys: String, CodingKey {
            case fullName = "full_name"
            case declaredDirectly = "declared_directly"
        }
    }

    struct Source: Decodable, Sendable {
        struct Versions: Decodable, Sendable {
            let versionScheme: Int?

            enum CodingKeys: String, CodingKey {
                case versionScheme = "version_scheme"
            }
        }

        let tap: String?
        let versions: Versions?
    }

    let time: Double?
    let installedOnRequest: Bool?
    let aliases: [String]?
    let runtimeDependencies: [Dependency]?
    let source: Source?

    enum CodingKeys: String, CodingKey {
        case time
        case installedOnRequest = "installed_on_request"
        case aliases
        case runtimeDependencies = "runtime_dependencies"
        case source
    }
}

struct CaskArtifactEntryDTO: Decodable, Sendable {
    let appNames: [String]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        var names: [String] = []
        if let appKey = DynamicCodingKey(stringValue: "app"), container.contains(appKey) {
            if let list = try? container.decode([String].self, forKey: appKey) {
                names.append(contentsOf: list)
            } else if let mixed = try? container.decode([AnyAppArtifactToken].self, forKey: appKey) {
                names.append(contentsOf: mixed.compactMap(\.name))
            }
        }
        self.appNames = names
    }

    private struct AnyAppArtifactToken: Decodable {
        let name: String?

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                self.name = string
            } else {
                self.name = nil
            }
        }
    }
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

struct CaskReceiptDTO: Decodable, Sendable {
    struct Source: Decodable, Sendable {
        let tap: String?
        let version: String?
    }

    struct FormulaDepEntry: Decodable, Sendable {
        let fullName: String?

        enum CodingKeys: String, CodingKey {
            case fullName = "full_name"
        }
    }

    struct RuntimeDepsObject: Decodable, Sendable {
        let formula: [FormulaDepEntry]?
    }

    let installedOnRequest: Bool?
    let source: Source?
    let uninstallArtifacts: [CaskArtifactEntryDTO]?
    let formulaDependencies: [String]

    enum CodingKeys: String, CodingKey {
        case installedOnRequest = "installed_on_request"
        case source
        case uninstallArtifacts = "uninstall_artifacts"
        case runtimeDependencies = "runtime_dependencies"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.installedOnRequest = try container.decodeIfPresent(Bool.self, forKey: .installedOnRequest)
        self.source = try container.decodeIfPresent(Source.self, forKey: .source)
        self.uninstallArtifacts = try container.decodeIfPresent(
            [CaskArtifactEntryDTO].self, forKey: .uninstallArtifacts)

        if let obj = try? container.decode(RuntimeDepsObject.self, forKey: .runtimeDependencies) {
            self.formulaDependencies = (obj.formula ?? []).compactMap(\.fullName)
        } else if let list = try? container.decode([String].self, forKey: .runtimeDependencies) {
            self.formulaDependencies = list
        } else {
            self.formulaDependencies = []
        }
    }
}

struct CaskMetadataConfigDTO: Decodable, Sendable {
    struct DefaultConfig: Decodable, Sendable {
        let appdir: String?
    }

    let defaultConfig: DefaultConfig?

    enum CodingKeys: String, CodingKey {
        case defaultConfig = "default"
    }
}

struct CaskMetadataFileDTO: Decodable, Sendable {
    struct DependsOn: Decodable, Sendable {
        let formula: [String]?
        let cask: [String]?
    }

    let version: String?
    let tap: String?
    let autoUpdates: Bool?
    let dependsOn: DependsOn?
    let artifacts: [CaskArtifactEntryDTO]?

    enum CodingKeys: String, CodingKey {
        case version
        case tap
        case autoUpdates = "auto_updates"
        case dependsOn = "depends_on"
        case artifacts
    }
}

struct ParsedCaskMetadata: Sendable {
    let dirVersion: String
    let version: String?
    let tap: String?
    let autoUpdates: Bool?
    let formulaDeps: [String]
    let caskDeps: [String]
    let appNames: [String]

    init(dirVersion: String) {
        self.dirVersion = dirVersion
        self.version = nil
        self.tap = nil
        self.autoUpdates = nil
        self.formulaDeps = []
        self.caskDeps = []
        self.appNames = []
    }

    init(dto: CaskMetadataFileDTO, dirVersion: String) {
        self.dirVersion = dirVersion
        self.version = dto.version
        self.tap = dto.tap
        self.autoUpdates = dto.autoUpdates
        self.formulaDeps = dto.dependsOn?.formula ?? []
        self.caskDeps = dto.dependsOn?.cask ?? []
        self.appNames = (dto.artifacts ?? []).flatMap(\.appNames)
    }

    /// Minimal non-executing lexical parser for legacy `Casks/<token>.rb` metadata fallbacks.
    static func parseRubyFallback(_ text: String, dirVersion: String) -> ParsedCaskMetadata {
        var version: String?
        var autoUpdates: Bool?
        var formulaDeps: [String] = []
        var caskDeps: [String] = []
        var appNames: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("version "), let quoted = extractFirstQuotedLiteral(in: line) {
                version = quoted
            } else if line.hasPrefix("auto_updates ") {
                if line.contains("true") { autoUpdates = true }
                if line.contains("false") { autoUpdates = false }
            } else if line.hasPrefix("app "), let quoted = extractFirstQuotedLiteral(in: line) {
                appNames.append(quoted)
            } else if line.hasPrefix("depends_on ") {
                if let range = line.range(of: "formula:") {
                    formulaDeps.append(contentsOf: extractAllQuotedLiterals(in: String(line[range.upperBound...])))
                } else if let range = line.range(of: "cask:") {
                    caskDeps.append(contentsOf: extractAllQuotedLiterals(in: String(line[range.upperBound...])))
                }
            }
        }
        return ParsedCaskMetadata(
            dirVersion: dirVersion,
            version: version,
            tap: nil,
            autoUpdates: autoUpdates,
            formulaDeps: formulaDeps,
            caskDeps: caskDeps,
            appNames: appNames
        )
    }

    private init(
        dirVersion: String,
        version: String?,
        tap: String?,
        autoUpdates: Bool?,
        formulaDeps: [String],
        caskDeps: [String],
        appNames: [String]
    ) {
        self.dirVersion = dirVersion
        self.version = version
        self.tap = tap
        self.autoUpdates = autoUpdates
        self.formulaDeps = formulaDeps
        self.caskDeps = caskDeps
        self.appNames = appNames
    }

    private static func extractFirstQuotedLiteral(in line: String) -> String? {
        extractAllQuotedLiterals(in: line).first
    }

    private static func extractAllQuotedLiterals(in text: String) -> [String] {
        var results: [String] = []
        var activeQuote: Character?
        var buffer = ""
        for ch in text {
            if let q = activeQuote {
                if ch == q {
                    if !buffer.isEmpty { results.append(buffer) }
                    buffer = ""
                    activeQuote = nil
                } else {
                    buffer.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
                buffer = ""
            }
        }
        return results
    }
}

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
        guard status.exists, !status.isSymlink, let data = try? Data(contentsOf: url) else { return nil }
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

    static func resolveAppDir(configAppDir: String?, paths: AppPaths) -> URL {
        if let configAppDir = nonEmpty(configAppDir) {
            return AppPaths.expandTilde(configAppDir, homeDirectoryURL: paths.homeDirectoryURL)
        }
        return paths.homebrewCaskAppDirURL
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
            let resolved =
                trimmed.hasPrefix("/") ? trimmed : appDir.appendingPathComponent(trimmed, isDirectory: true).path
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

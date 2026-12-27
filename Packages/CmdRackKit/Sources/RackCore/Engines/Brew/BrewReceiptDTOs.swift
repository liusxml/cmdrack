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
                var strings: [String] = []
                var explicitTarget: String?
                for token in mixed {
                    if let target = token.target {
                        explicitTarget = target
                    } else if let name = token.name {
                        strings.append(name)
                    }
                }
                if let explicitTarget, !explicitTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    names.append(explicitTarget)
                } else {
                    names.append(contentsOf: strings)
                }
            }
        }
        self.appNames = names
    }

    private struct AnyAppArtifactToken: Decodable {
        let name: String?
        let target: String?

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                self.name = string
                self.target = nil
            } else if let targetObj = try? container.decode(TargetObject.self) {
                self.name = nil
                self.target = targetObj.target
            } else {
                self.name = nil
                self.target = nil
            }
        }

        private struct TargetObject: Decodable {
            let target: String?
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
    struct Entry: Decodable, Sendable {
        let appdir: String?
    }

    let explicit: Entry?
    let env: Entry?
    let defaultConfig: Entry?

    enum CodingKeys: String, CodingKey {
        case explicit
        case env
        case defaultConfig = "default"
    }

    var resolvedAppDir: String? {
        BrewReceiptScanner.nonEmpty(explicit?.appdir)
            ?? BrewReceiptScanner.nonEmpty(env?.appdir)
            ?? BrewReceiptScanner.nonEmpty(defaultConfig?.appdir)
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
            } else if line.hasPrefix("app ") {
                if let range = line.range(of: "target:"),
                    let target = extractFirstQuotedLiteral(in: String(line[range.upperBound...]))
                {
                    appNames.append(target)
                } else if let quoted = extractFirstQuotedLiteral(in: line) {
                    appNames.append(quoted)
                }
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

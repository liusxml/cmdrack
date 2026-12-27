import Foundation

// MARK: - Internal Wire DTOs & Safe JSONValue

internal enum JSONValue: Decodable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            var dict: [String: JSONValue] = [:]
            for key in container.allKeys {
                dict[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
            }
            self = .object(dict)
        } else if var unkeyed = try? decoder.unkeyedContainer() {
            var items: [JSONValue] = []
            while !unkeyed.isAtEnd {
                items.append(try unkeyed.decode(JSONValue.self))
            }
            self = .array(items)
        } else {
            let single = try decoder.singleValueContainer()
            if single.decodeNil() {
                self = .null
            } else if let boolValue = try? single.decode(Bool.self) {
                self = .bool(boolValue)
            } else if let doubleValue = try? single.decode(Double.self) {
                self = .number(doubleValue)
            } else if let stringValue = try? single.decode(String.self) {
                self = .string(stringValue)
            } else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Unsupported JSON value."
                )
            }
        }
    }

    internal struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}

internal struct BrewFormulaVersionsDTO: Decodable, Sendable {
    let stable: String?
    let head: String?
}

internal struct BrewFormulaInstalledDTO: Decodable, Sendable {
    let version: String
    let installedOnRequest: Bool?

    enum CodingKeys: String, CodingKey {
        case version
        case installedOnRequest = "installed_on_request"
    }
}

internal struct BrewFormulaCatalogDTO: Decodable, Sendable {
    let name: String
    let fullName: String?
    let tap: String?
    let oldnames: [String]?
    let aliases: [String]?
    let desc: String?
    let homepage: String?
    let versions: BrewFormulaVersionsDTO?
    let dependencies: [String]?
    let caveats: String?
    let installed: [BrewFormulaInstalledDTO]?
    let linkedKeg: String?
    let kegOnly: Bool?
    let pinned: Bool?
    let pinnedVersion: String?
    let service: JSONValue?
    let outdated: Bool?
    let deprecated: Bool?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case fullName = "full_name"
        case tap
        case oldnames
        case aliases
        case desc
        case homepage
        case versions
        case dependencies
        case caveats
        case installed
        case linkedKeg = "linked_keg"
        case kegOnly = "keg_only"
        case pinned
        case pinnedVersion = "pinned_version"
        case service
        case outdated
        case deprecated
        case disabled
    }

    internal var hasServiceDefinition: Bool {
        guard let service else { return false }
        if case .null = service { return false }
        return true
    }

    internal var resolvedInstalledOnRequest: Bool? {
        installed?.last?.installedOnRequest ?? installed?.first?.installedOnRequest
    }

    func toCatalogRecord() -> BrewCatalogRecord {
        BrewCatalogRecord(
            kind: .formula,
            token: name,
            fullName: fullName ?? name,
            displayName: name,
            aliasesText: (aliases ?? []).joined(separator: " "),
            oldnamesText: (oldnames ?? []).joined(separator: " "),
            desc: desc ?? "",
            version: versions?.stable ?? versions?.head ?? "",
            tap: tap ?? "homebrew/core",
            runtimeOwner: RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: name),
            hasPkgArtifact: false,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }

    func toInstalledInventoryRecord(updatedAt: Date) -> InstalledInventoryRecord {
        let installedVersion = installed?.last?.version ?? linkedKeg ?? versions?.stable ?? ""
        return InstalledInventoryRecord(
            kind: .formula,
            token: name,
            tap: tap ?? "homebrew/core",
            installedVersion: installedVersion,
            outdated: outdated ?? false,
            pinned: pinned ?? false,
            pinnedVersion: pinnedVersion,
            installedOnRequest: resolvedInstalledOnRequest,
            hasService: hasServiceDefinition,
            kegOnly: kegOnly ?? false,
            autoUpdates: false,
            appPaths: [],
            updatedAt: updatedAt
        )
    }

    func toPackageDetail() -> BrewPackageDetail {
        BrewPackageDetail(
            kind: .formula,
            token: name,
            fullName: fullName ?? name,
            displayName: name,
            desc: desc ?? "",
            homepage: homepage ?? "",
            version: versions?.stable ?? versions?.head ?? "",
            tap: tap ?? "homebrew/core",
            installedVersions: (installed ?? []).map(\.version),
            outdated: outdated ?? false,
            pinned: pinned ?? false,
            pinnedVersion: pinnedVersion,
            installedOnRequest: resolvedInstalledOnRequest,
            hasService: hasServiceDefinition,
            kegOnly: kegOnly ?? false,
            autoUpdates: false,
            dependencies: dependencies ?? [],
            caveats: caveats,
            appPaths: [],
            hasPkgArtifact: false,
            requiresElevation: false,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }
}

internal struct BrewCaskCatalogDTO: Decodable, Sendable {
    let token: String
    let fullToken: String?
    let oldTokens: [String]?
    let tap: String?
    let name: [String]?
    let desc: String?
    let homepage: String?
    let version: String?
    let installed: String?
    let outdated: Bool?
    let pinned: Bool?
    let pinnedVersion: String?
    let autoUpdates: Bool?
    let artifacts: [JSONValue]?
    let caveats: String?
    let deprecated: Bool?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case token
        case fullToken = "full_token"
        case oldTokens = "old_tokens"
        case tap
        case name
        case desc
        case homepage
        case version
        case installed
        case outdated
        case pinned
        case pinnedVersion = "pinned_version"
        case autoUpdates = "auto_updates"
        case artifacts
        case caveats
        case deprecated
        case disabled
    }

    func toCatalogRecord() -> BrewCatalogRecord {
        let artifactList = artifacts ?? []
        return BrewCatalogRecord(
            kind: .cask,
            token: token,
            fullName: fullToken ?? token,
            displayName: name?.first ?? token,
            aliasesText: "",
            oldnamesText: (oldTokens ?? []).joined(separator: " "),
            desc: desc ?? "",
            version: version ?? "",
            tap: tap ?? "homebrew/cask",
            runtimeOwner: nil,
            hasPkgArtifact: BrewService.hasPkgOrInstallerArtifact(in: artifactList),
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }

    func toInstalledInventoryRecord(paths: AppPaths, updatedAt: Date) -> InstalledInventoryRecord {
        let artifactList = artifacts ?? []
        return InstalledInventoryRecord(
            kind: .cask,
            token: token,
            tap: tap ?? "homebrew/cask",
            installedVersion: installed ?? version ?? "",
            outdated: outdated ?? false,
            pinned: pinned ?? false,
            pinnedVersion: pinnedVersion,
            installedOnRequest: nil,
            hasService: false,
            kegOnly: false,
            autoUpdates: autoUpdates ?? false,
            appPaths: BrewService.extractCaskAppPaths(from: artifactList, paths: paths),
            updatedAt: updatedAt
        )
    }

    func toPackageDetail(paths: AppPaths) -> BrewPackageDetail {
        let artifactList = artifacts ?? []
        let installedVersions = installed.map { [$0] } ?? []
        return BrewPackageDetail(
            kind: .cask,
            token: token,
            fullName: fullToken ?? token,
            displayName: name?.first ?? token,
            desc: desc ?? "",
            homepage: homepage ?? "",
            version: version ?? "",
            tap: tap ?? "homebrew/cask",
            installedVersions: installedVersions,
            outdated: outdated ?? false,
            pinned: pinned ?? false,
            pinnedVersion: pinnedVersion,
            installedOnRequest: nil,
            hasService: false,
            kegOnly: false,
            autoUpdates: autoUpdates ?? false,
            dependencies: [],
            caveats: caveats,
            appPaths: BrewService.extractCaskAppPaths(from: artifactList, paths: paths),
            hasPkgArtifact: BrewService.hasPkgOrInstallerArtifact(in: artifactList),
            requiresElevation: !BrewService.elevationReasons(forCaskArtifacts: artifactList).isEmpty,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }
}

internal struct BrewInfoWireDTO: Decodable, Sendable {
    let formulae: [BrewFormulaCatalogDTO]
    let casks: [BrewCaskCatalogDTO]

    enum CodingKeys: String, CodingKey {
        case formulae
        case casks
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formulae = try container.decodeIfPresent([BrewFormulaCatalogDTO].self, forKey: .formulae) ?? []
        self.casks = try container.decodeIfPresent([BrewCaskCatalogDTO].self, forKey: .casks) ?? []
    }
}

internal struct BrewVulnsWireDTO: Decodable, Sendable {
    let findings: [BrewVulnerabilityFinding]
    let checked: Int
    let complete: Bool
    let outdatedWithoutSBOM: [String]
    let skippedFormulae: [String]
    let unscannedFormulae: [String]
    let unscannedFormulaeReasons: [String: String]

    enum CodingKeys: String, CodingKey {
        case findings
        case checked
        case complete
        case outdatedWithoutSBOM = "outdated_without_sbom"
        case skippedFormulae = "skipped_formulae"
        case unscannedFormulae = "unscanned_formulae"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.findings = try container.decodeIfPresent([BrewVulnerabilityFinding].self, forKey: .findings) ?? []
        self.checked = try container.decodeIfPresent(Int.self, forKey: .checked) ?? 0
        self.complete = try container.decodeIfPresent(Bool.self, forKey: .complete) ?? true
        self.outdatedWithoutSBOM =
            try container.decodeIfPresent([String].self, forKey: .outdatedWithoutSBOM) ?? []
        self.skippedFormulae = try container.decodeIfPresent([String].self, forKey: .skippedFormulae) ?? []
        if let reasonMap = try? container.decode([String: String].self, forKey: .unscannedFormulae) {
            self.unscannedFormulaeReasons = reasonMap
            self.unscannedFormulae = reasonMap.keys.sorted()
        } else {
            self.unscannedFormulae = try container.decodeIfPresent([String].self, forKey: .unscannedFormulae) ?? []
            self.unscannedFormulaeReasons = [:]
        }
    }
}

internal struct BrewDoctorWireDTO: Decodable, Sendable {
    let tier: BrewDoctorTier
    let findings: [BrewDoctorFinding]

    enum CodingKeys: String, CodingKey {
        case tier
        case findings
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tier = try container.decodeIfPresent(BrewDoctorTier.self, forKey: .tier) ?? 1
        self.findings = try container.decodeIfPresent([BrewDoctorFinding].self, forKey: .findings) ?? []
    }
}

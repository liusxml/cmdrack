public import Foundation

public struct BrewVulnerabilityEntry: Codable, Sendable, Equatable {
    public let id: String
    public let severity: String
    public let summary: String?
    public let aliases: [String]
    public let fixedVersions: [String]

    public enum CodingKeys: String, CodingKey {
        case id
        case severity
        case summary
        case aliases
        case fixedVersions = "fixed_versions"
    }

    public init(
        id: String,
        severity: String,
        summary: String? = nil,
        aliases: [String] = [],
        fixedVersions: [String] = []
    ) {
        self.id = id
        self.severity = severity
        self.summary = summary
        self.aliases = aliases
        self.fixedVersions = fixedVersions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.severity = try container.decodeIfPresent(String.self, forKey: .severity) ?? "UNKNOWN"
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        self.fixedVersions = try container.decodeIfPresent([String].self, forKey: .fixedVersions) ?? []
    }

    public var hasFixAvailable: Bool {
        !fixedVersions.isEmpty
    }

    public var isHighOrCritical: Bool {
        let upper = severity.uppercased()
        return upper == "HIGH" || upper == "CRITICAL"
    }
}

public struct BrewVulnerabilityFinding: Codable, Sendable, Equatable {
    public let formula: String
    public let version: String
    public let tag: String?
    public let repoURL: String?
    public let vulnerabilities: [BrewVulnerabilityEntry]
    public let patched: [String]
    public let patchedAdvisories: [BrewVulnerabilityEntry]

    public enum CodingKeys: String, CodingKey {
        case formula
        case version
        case tag
        case repoURL = "repo_url"
        case vulnerabilities
        case patched
        case patchedAdvisories = "patched_advisories"
    }

    public init(
        formula: String,
        version: String,
        tag: String? = nil,
        repoURL: String? = nil,
        vulnerabilities: [BrewVulnerabilityEntry] = [],
        patched: [String] = [],
        patchedAdvisories: [BrewVulnerabilityEntry] = []
    ) {
        self.formula = formula
        self.version = version
        self.tag = tag
        self.repoURL = repoURL
        self.vulnerabilities = vulnerabilities
        self.patchedAdvisories = patchedAdvisories
        if patched.isEmpty && !patchedAdvisories.isEmpty {
            self.patched = patchedAdvisories.map(\.id)
        } else {
            self.patched = patched
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formula = try container.decode(String.self, forKey: .formula)
        self.version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        self.tag = try container.decodeIfPresent(String.self, forKey: .tag)
        self.repoURL = try container.decodeIfPresent(String.self, forKey: .repoURL)
        self.vulnerabilities =
            try container.decodeIfPresent([BrewVulnerabilityEntry].self, forKey: .vulnerabilities) ?? []
        if let advisoryObjects = try? container.decode([BrewVulnerabilityEntry].self, forKey: .patched) {
            self.patchedAdvisories = advisoryObjects
            self.patched = advisoryObjects.map(\.id)
        } else {
            let decodedAdvisories =
                try container.decodeIfPresent([BrewVulnerabilityEntry].self, forKey: .patchedAdvisories) ?? []
            let decodedIDs =
                try container.decodeIfPresent([String].self, forKey: .patched) ?? decodedAdvisories.map(\.id)
            self.patchedAdvisories = decodedAdvisories
            self.patched = decodedIDs
        }
    }
}

public struct BrewVulnsReport: Codable, Sendable, Equatable {
    public let findings: [BrewVulnerabilityFinding]
    public let checked: Int
    public let complete: Bool
    public let outdatedWithoutSBOM: [String]
    public let skippedFormulae: [String]
    public let unscannedFormulae: [String]
    public let unscannedFormulaeReasons: [String: String]
    public let updatedAt: Date

    public enum CodingKeys: String, CodingKey {
        case findings
        case checked
        case complete
        case outdatedWithoutSBOM = "outdated_without_sbom"
        case skippedFormulae = "skipped_formulae"
        case unscannedFormulae = "unscanned_formulae"
        case unscannedFormulaeReasons = "unscanned_formulae_reasons"
        case updatedAt = "updated_at"
    }

    public init(
        findings: [BrewVulnerabilityFinding] = [],
        checked: Int = 0,
        complete: Bool = true,
        outdatedWithoutSBOM: [String] = [],
        skippedFormulae: [String] = [],
        unscannedFormulae: [String] = [],
        unscannedFormulaeReasons: [String: String] = [:],
        updatedAt: Date = Date()
    ) {
        self.findings = findings
        self.checked = checked
        self.complete = complete
        self.outdatedWithoutSBOM = outdatedWithoutSBOM
        self.skippedFormulae = skippedFormulae
        self.unscannedFormulaeReasons = unscannedFormulaeReasons
        if unscannedFormulae.isEmpty && !unscannedFormulaeReasons.isEmpty {
            self.unscannedFormulae = unscannedFormulaeReasons.keys.sorted()
        } else {
            self.unscannedFormulae = unscannedFormulae
        }
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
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
            let decodedReasons =
                try container.decodeIfPresent([String: String].self, forKey: .unscannedFormulaeReasons) ?? [:]
            let decodedNames =
                try container.decodeIfPresent([String].self, forKey: .unscannedFormulae)
                ?? decodedReasons.keys.sorted()
            self.unscannedFormulaeReasons = decodedReasons
            self.unscannedFormulae = decodedNames
        }
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public var ok: Bool {
        complete && findings.isEmpty
    }

    public var highSeverityFixableCount: Int {
        findings.reduce(into: 0) { count, finding in
            count += finding.vulnerabilities.filter { $0.isHighOrCritical && $0.hasFixAvailable }.count
        }
    }
}

public enum BrewDoctorTier: Codable, Sendable, Equatable, Hashable, ExpressibleByIntegerLiteral {
    case numeric(Int)
    case unsupported

    public init(integerLiteral value: Int) {
        self = .numeric(value)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self = .numeric(intValue)
        } else if let strValue = try? container.decode(String.self) {
            let trimmed = strValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "unsupported" {
                self = .unsupported
            } else if let parsed = Int(trimmed) {
                self = .numeric(parsed)
            } else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unsupported brew doctor tier '\(strValue)'."
                )
            }
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected integer or 'unsupported' for brew doctor tier."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .numeric(value):
            try container.encode(value)
        case .unsupported:
            try container.encode("unsupported")
        }
    }
}

public struct BrewDoctorRemediation: Codable, Sendable, Equatable {
    public let commands: [String]
    public let text: String

    public init(commands: [String] = [], text: String = "") {
        self.commands = commands
        self.text = text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commands = try container.decodeIfPresent([String].self, forKey: .commands) ?? []
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
    }
}

public struct BrewDoctorFinding: Codable, Sendable, Equatable {
    public let text: String
    public let tier: BrewDoctorTier
    public let affects: [String]
    public let links: [String]
    public let remediation: BrewDoctorRemediation?

    public init(
        text: String,
        tier: BrewDoctorTier = 1,
        affects: [String] = [],
        links: [String] = [],
        remediation: BrewDoctorRemediation? = nil
    ) {
        self.text = text
        self.tier = tier
        self.affects = affects
        self.links = links
        self.remediation = remediation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.tier = try container.decodeIfPresent(BrewDoctorTier.self, forKey: .tier) ?? 1
        self.affects = try container.decodeIfPresent([String].self, forKey: .affects) ?? []
        self.links = try container.decodeIfPresent([String].self, forKey: .links) ?? []
        self.remediation = try container.decodeIfPresent(BrewDoctorRemediation.self, forKey: .remediation)
    }
}

public struct BrewDoctorReport: Codable, Sendable, Equatable {
    public let ok: Bool
    public let tier: BrewDoctorTier
    public let findings: [BrewDoctorFinding]
    public let usedPlainTextFallback: Bool
    public let updatedAt: Date

    public init(
        ok: Bool,
        tier: BrewDoctorTier = 1,
        findings: [BrewDoctorFinding] = [],
        usedPlainTextFallback: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.ok = ok
        self.tier = tier
        self.findings = findings
        self.usedPlainTextFallback = usedPlainTextFallback
        self.updatedAt = updatedAt
    }
}

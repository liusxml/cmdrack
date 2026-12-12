import Foundation

/// Reason why `RuntimeGuardrail` assigned a Homebrew formula request to either `vfox` or `brew`.
public enum RuntimeOwnershipReason: String, Codable, Sendable, Equatable, Hashable {
    /// The requested top-level formula matches a language runtime managed by `vfox`.
    case managedLanguageRuntime = "managed_language_runtime"
    /// Indirect dependencies of another package are never intercepted by the runtime guardrail.
    case indirectDependency = "indirect_dependency"
    /// The formula is not a managed language runtime (including derived CLI/LSP/linter tools).
    case notLanguageRuntime = "not_language_runtime"
    /// The local `vfox` plugin catalog is populated and does not offer the mapped plugin.
    case vfoxPluginUnavailableInCatalog = "vfox_plugin_unavailable_in_catalog"
}

/// Classification result describing whether a Homebrew formula installation should be redirected to `vfox`.
public struct OwnershipClassification: Codable, Sendable, Equatable, Hashable {
    public let formulaToken: String
    public let normalizedBaseToken: String
    public let owner: EngineKind
    public let vfoxPlugin: String?
    public let suggestedVersion: String?
    public let reason: RuntimeOwnershipReason
    public let isCatalogVerified: Bool

    public init(
        formulaToken: String,
        normalizedBaseToken: String,
        owner: EngineKind,
        vfoxPlugin: String? = nil,
        suggestedVersion: String? = nil,
        reason: RuntimeOwnershipReason,
        isCatalogVerified: Bool = false
    ) {
        self.formulaToken = formulaToken
        self.normalizedBaseToken = normalizedBaseToken
        self.owner = owner
        self.vfoxPlugin = vfoxPlugin
        self.suggestedVersion = suggestedVersion
        self.reason = reason
        self.isCatalogVerified = isCatalogVerified
    }

    public var shouldRedirectToVfox: Bool {
        owner == .vfox && vfoxPlugin != nil
    }
}

/// Enforces CmdRack's engine ownership boundary: language SDKs belong to `vfox`,
/// while CLI tools, GUI apps, derived developer tools, and indirect dependencies remain in Homebrew.
public struct RuntimeGuardrail: Sendable {
    /// Exact `Formula base token -> vfox plugin` mapping aligned with `docs/designs/cmdrack-v0.1-design.md`.
    /// Uses exact base-token matching (never prefix matching) so derived tools like `node_exporter`,
    /// `rust-analyzer`, `rustup`, `gojq`, `golangci-lint`, `pyenv-virtualenv`, `maven-completion`,
    /// `php-cs-fixer`, and `ruby-build` are never intercepted.
    public static let builtinFormulaToVfoxPlugin: [String: String] = [
        "node": "nodejs",
        "nodejs": "nodejs",
        "python": "python",
        "python3": "python",
        "openjdk": "java",
        "java": "java",
        "go": "golang",
        "golang": "golang",
        "rust": "rust",
        "bun": "bun",
        "maven": "maven",
        "gradle": "gradle",
        "ruby": "ruby",
        "php": "php",
        "zig": "zig",
        "elixir": "elixir",
        "dotnet": "dotnet",
    ]

    private let catalogStore: CatalogStore?

    public init(catalogStore: CatalogStore? = nil) {
        self.catalogStore = catalogStore
    }

    /// Classifies `formulaToken` against the built-in ownership mapping and, when a `CatalogStore`
    /// with a populated `vfox_plugins_catalog` is available, verifies the mapped plugin exists there.
    /// Gracefully falls back to the built-in mapping when `catalogStore` is `nil` or its plugin catalog is empty.
    public func classify(
        formulaToken: String,
        isDirectUserRequest: Bool = true
    ) throws(RackError) -> OwnershipClassification {
        let parsed = Self.parseFormulaToken(formulaToken)
        guard isDirectUserRequest else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .indirectDependency
            )
        }

        guard let mappedPlugin = Self.resolveMappedPlugin(for: parsed) else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .notLanguageRuntime
            )
        }

        guard let catalogStore else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .vfox,
                vfoxPlugin: mappedPlugin,
                suggestedVersion: parsed.versionSuffix,
                reason: .managedLanguageRuntime,
                isCatalogVerified: false
            )
        }

        if let pluginRecord = try catalogStore.vfoxPlugin(named: mappedPlugin) {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .vfox,
                vfoxPlugin: pluginRecord.name,
                suggestedVersion: parsed.versionSuffix,
                reason: .managedLanguageRuntime,
                isCatalogVerified: true
            )
        }

        let catalogIsPopulated = !(try catalogStore.listVfoxPlugins().isEmpty)
        if catalogIsPopulated {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .vfoxPluginUnavailableInCatalog,
                isCatalogVerified: true
            )
        }

        return OwnershipClassification(
            formulaToken: formulaToken,
            normalizedBaseToken: parsed.baseToken,
            owner: .vfox,
            vfoxPlugin: mappedPlugin,
            suggestedVersion: parsed.versionSuffix,
            reason: .managedLanguageRuntime,
            isCatalogVerified: false
        )
    }

    /// Pure classification helper accepting an explicit set of available `vfox` plugin names.
    /// When `availablePlugins` is empty, falls back to the built-in runtime mapping (`isCatalogVerified == false`).
    public static func classify(
        formulaToken: String,
        availablePlugins: Set<String> = [],
        isDirectUserRequest: Bool = true
    ) -> OwnershipClassification {
        let parsed = parseFormulaToken(formulaToken)
        guard isDirectUserRequest else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .indirectDependency
            )
        }

        guard let mappedPlugin = resolveMappedPlugin(for: parsed) else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .notLanguageRuntime
            )
        }

        guard !availablePlugins.isEmpty else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .vfox,
                vfoxPlugin: mappedPlugin,
                suggestedVersion: parsed.versionSuffix,
                reason: .managedLanguageRuntime,
                isCatalogVerified: false
            )
        }

        let normalizedCatalog = Set(
            availablePlugins.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if normalizedCatalog.contains(mappedPlugin) {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .vfox,
                vfoxPlugin: mappedPlugin,
                suggestedVersion: parsed.versionSuffix,
                reason: .managedLanguageRuntime,
                isCatalogVerified: true
            )
        }

        return OwnershipClassification(
            formulaToken: formulaToken,
            normalizedBaseToken: parsed.baseToken,
            owner: .brew,
            reason: .vfoxPluginUnavailableInCatalog,
            isCatalogVerified: true
        )
    }

    /// Returns `"vfox"` when `formulaToken` maps to a built-in language runtime, or `nil` otherwise.
    /// Used when projecting `brew_catalog.runtime_owner` during catalog sync.
    public static func runtimeOwnerTag(forFormulaToken formulaToken: String) -> String? {
        let parsed = parseFormulaToken(formulaToken)
        return resolveMappedPlugin(for: parsed) == nil ? nil : EngineKind.vfox.rawValue
    }

    // MARK: - Token Normalization & Parsing

    private struct ParsedFormulaToken: Equatable {
        let baseToken: String
        let versionSuffix: String?
        let hasInvalidVersionSuffix: Bool
    }

    private static func resolveMappedPlugin(for parsed: ParsedFormulaToken) -> String? {
        guard !parsed.hasInvalidVersionSuffix, !parsed.baseToken.isEmpty else {
            return nil
        }
        return builtinFormulaToVfoxPlugin[parsed.baseToken]
    }

    private static func parseFormulaToken(_ rawToken: String) -> ParsedFormulaToken {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedFormulaToken(baseToken: "", versionSuffix: nil, hasInvalidVersionSuffix: false)
        }

        // Strip optional Homebrew tap qualification (e.g. `homebrew/core/node@22` -> `node@22`).
        let bareToken: String
        if let lastSlash = trimmed.lastIndex(of: "/") {
            bareToken = String(trimmed[trimmed.index(after: lastSlash)...])
        } else {
            bareToken = trimmed
        }

        let lowered = bareToken.lowercased()
        guard let atIndex = lowered.firstIndex(of: "@") else {
            return ParsedFormulaToken(baseToken: lowered, versionSuffix: nil, hasInvalidVersionSuffix: false)
        }

        let base = String(lowered[..<atIndex])
        let suffix = String(lowered[lowered.index(after: atIndex)...])
        guard isValidVersionSuffix(suffix) else {
            return ParsedFormulaToken(baseToken: base, versionSuffix: nil, hasInvalidVersionSuffix: true)
        }

        return ParsedFormulaToken(baseToken: base, versionSuffix: suffix, hasInvalidVersionSuffix: false)
    }

    private static func isValidVersionSuffix(_ suffix: String) -> Bool {
        guard let firstScalar = suffix.unicodeScalars.first else {
            return false
        }
        guard firstScalar.value >= 0x30 && firstScalar.value <= 0x39 else {
            return false
        }
        for scalar in suffix.unicodeScalars {
            let value = scalar.value
            let isAllowed =
                (value >= 0x30 && value <= 0x39)
                || (value >= 0x61 && value <= 0x7A)
                || scalar == "."
                || scalar == "_"
                || scalar == "-"
            if !isAllowed {
                return false
            }
        }
        return true
    }
}

/// Enforces CmdRack's engine ownership boundary: language SDKs belong to `vfox`,
/// while CLI tools, GUI apps, derived developer tools, and indirect dependencies remain in Homebrew.
public struct RuntimeGuardrail: Sendable {
    /// Exact `Formula base token -> vfox plugin` mapping aligned with `docs/designs/cmdrack-v0.1-design.md`.
    public static let builtinFormulaToVfoxPlugin: [String: String] =
        RuntimeOwnershipClassifier.builtinFormulaToVfoxPlugin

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
        let parsed = RuntimeOwnershipClassifier.parseFormulaToken(formulaToken)
        guard isDirectUserRequest else {
            return OwnershipClassification(
                formulaToken: formulaToken,
                normalizedBaseToken: parsed.baseToken,
                owner: .brew,
                reason: .indirectDependency
            )
        }

        guard let mappedPlugin = RuntimeOwnershipClassifier.resolveMappedPlugin(for: parsed) else {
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

        let snapshot = try catalogStore.vfoxPluginLookupSnapshot(named: mappedPlugin)
        if let pluginRecord = snapshot.plugin {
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

        if !snapshot.isCatalogEmpty {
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
        RuntimeOwnershipClassifier.classify(
            formulaToken: formulaToken,
            availablePlugins: availablePlugins,
            isDirectUserRequest: isDirectUserRequest
        )
    }

    /// Returns `"vfox"` when `formulaToken` maps to a built-in language runtime, or `nil` otherwise.
    /// Used when projecting `brew_catalog.runtime_owner` during catalog sync.
    public static func runtimeOwnerTag(forFormulaToken formulaToken: String) -> String? {
        RuntimeOwnershipClassifier.runtimeOwnerTag(forFormulaToken: formulaToken)
    }
}

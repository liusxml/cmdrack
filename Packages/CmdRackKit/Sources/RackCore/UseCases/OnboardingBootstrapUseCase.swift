public import Foundation

public struct OnboardingReadinessSnapshot: Sendable, Equatable {
    public let isCompleted: Bool
    public let isHomebrewInstalled: Bool
    public let isVfoxInstalled: Bool
    public let catalogFormulaCount: Int
    public let catalogCaskCount: Int
    public let vfoxPluginCount: Int

    public init(
        isCompleted: Bool, isHomebrewInstalled: Bool, isVfoxInstalled: Bool,
        catalogFormulaCount: Int, catalogCaskCount: Int, vfoxPluginCount: Int
    ) {
        self.isCompleted = isCompleted
        self.isHomebrewInstalled = isHomebrewInstalled
        self.isVfoxInstalled = isVfoxInstalled
        self.catalogFormulaCount = catalogFormulaCount
        self.catalogCaskCount = catalogCaskCount
        self.vfoxPluginCount = vfoxPluginCount
    }
}

/// Headless onboarding bootstrap & readiness coordinator shared by GUI shell and tests.
public struct OnboardingBootstrapUseCase: Sendable {
    public let paths: AppPaths
    private let stateStore: StateStore
    private let catalogStore: CatalogStore
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        stateStore: StateStore,
        catalogStore: CatalogStore,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.stateStore = stateStore
        self.catalogStore = catalogStore
        self.nowProvider = nowProvider
    }

    public func shouldPresentOnLaunch(isUITestMode: Bool = false) throws(RackError) -> Bool {
        if isUITestMode {
            return ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SHOW_ONBOARDING"] == "1"
        }
        return try !stateStore.isOnboardingCompleted()
    }

    public func readinessSnapshot() throws(RackError) -> OnboardingReadinessSnapshot {
        let completed = try stateStore.isOnboardingCompleted()
        let brewExists = UnsafeDarwinBridge.inspectPath(paths.homebrewExecutableURL.path).exists
        let vfoxExists = UnsafeDarwinBridge.inspectPath(paths.vfoxExecutableURL.path).exists
        let formulaCount = try catalogStore.brewCatalog.count(kind: .formula)
        let caskCount = try catalogStore.brewCatalog.count(kind: .cask)
        let pluginCount = try catalogStore.vfoxSnapshots.listPlugins().count
        return OnboardingReadinessSnapshot(
            isCompleted: completed,
            isHomebrewInstalled: brewExists,
            isVfoxInstalled: vfoxExists,
            catalogFormulaCount: formulaCount,
            catalogCaskCount: caskCount,
            vfoxPluginCount: pluginCount
        )
    }

    public func markCompleted() throws(RackError) {
        try stateStore.setOnboardingCompleted(true, updatedAt: nowProvider())
    }
}

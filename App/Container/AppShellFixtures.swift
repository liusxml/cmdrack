import Foundation
import RackCore

extension AppShellState {
    // MARK: - Isolated UI Test & Preview Fixture Seeding

    func seedIsolatedFixtures(seedDefaultQuickLaunch: Bool) {
        let now = Date()
        let showOnboarding = ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SHOW_ONBOARDING"] == "1"
        try? stateStore.setOnboardingCompleted(!showOnboarding, updatedAt: now)
        try? stateStore.setUIViewMode(.recommended, updatedAt: now)

        let formulae: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .formula,
                token: "jq",
                desc: "Lightweight and flexible command-line JSON processor",
                version: "1.7.1"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "ripgrep",
                aliasesText: "rg",
                desc: "Search tool like grep and The Silver Searcher",
                version: "14.1.1"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "node",
                desc: "Open-source, cross-platform JavaScript runtime environment",
                version: "22.14.0",
                runtimeOwner: "vfox"
            ),
            BrewCatalogRecord(
                kind: .formula,
                token: "python@3.13",
                desc: "Interpreted, interactive, object-oriented programming language",
                version: "3.13.2",
                runtimeOwner: "vfox"
            ),
        ]
        let casks: [BrewCatalogRecord] = [
            BrewCatalogRecord(
                kind: .cask,
                token: "coteditor",
                displayName: "CotEditor",
                desc: "Plain-text editor for web pages, program source codes and more",
                version: "5.1.0",
                tap: "homebrew/cask"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "ghostty",
                displayName: "Ghostty",
                desc: "Terminal emulator that uses platform-native UI and GPU acceleration",
                version: "1.1.0",
                tap: "homebrew/cask"
            ),
            BrewCatalogRecord(
                kind: .cask,
                token: "docker",
                displayName: "Docker Desktop",
                desc: "App to build and share containerised applications and microservices",
                version: "4.38.0",
                tap: "homebrew/cask",
                hasPkgArtifact: true
            ),
        ]
        _ = try? catalogStore.replaceBrewCatalog(kind: .formula, records: formulae)
        _ = try? catalogStore.replaceBrewCatalog(kind: .cask, records: casks)

        try? catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .formula,
                token: "jq",
                tap: "homebrew/core",
                installedVersion: "1.7.1",
                installedOnRequest: true
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.1.0",
                autoUpdates: true,
                appPaths: ["/Applications/CotEditor.app"]
            ),
        ])

        try? catalogStore.replaceVfoxPlugins([
            VfoxPluginRecord(
                name: "nodejs",
                description: "Node.js runtime plugin",
                homepage: "https://nodejs.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "python",
                description: "Python runtime plugin",
                homepage: "https://python.org",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
            VfoxPluginRecord(
                name: "golang",
                description: "Go runtime plugin",
                homepage: "https://go.dev",
                registryURL: VfoxService.defaultRegistryAddress,
                updatedAt: now
            ),
        ])

        let ceAlias = LaunchAlias(
            alias: "ce",
            targetPath: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            caskToken: "coteditor",
            origin: .autoCask,
            createdAt: now,
            updatedAt: now
        )
        try? stateStore.upsertLaunchAlias(ceAlias)
        try? stateStore.upsertShellEntry(ShellEntry(kind: .env, name: "APP_ENV", value: "dev", sortOrder: 0))
        try? stateStore.upsertShellEntry(ShellEntry(kind: .alias, name: "ll", value: "eza -la --git", sortOrder: 1))

        if seedDefaultQuickLaunch {
            let sampleApps = [
                InstalledAppRecord(
                    name: "CotEditor",
                    path: "/Applications/CotEditor.app",
                    bundleID: "com.coteditor.CotEditor",
                    version: "5.1.0"
                ),
                InstalledAppRecord(
                    name: "Ghostty",
                    path: "/Applications/Ghostty.app",
                    bundleID: "com.mitchellh.ghostty",
                    version: "1.1.0"
                ),
            ]
            let engine = quickLaunchEngine
            Task { await engine.loadIndex(apps: sampleApps, aliases: [ceAlias]) }
            quickLauncherController.updateIndex(QuickLaunchIndex(apps: sampleApps, aliases: [ceAlias]))
        }

        if let rawPlanID = ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_SEED_PLAN_ID"],
            let seededUUID = UUID(uuidString: rawPlanID)
        {
            let seededPlan = ActionPlan(
                planID: seededUUID,
                createdAt: now,
                source: .mcp,
                operations: [
                    PlanOperation(engine: .brew, action: .install, target: "jq"),
                    PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
                ]
            )
            _ = try? planStore.save(seededPlan, now: now)
        }
    }
}

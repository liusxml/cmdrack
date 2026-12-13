import Dispatch
import Foundation
import Testing

@testable import RackCore

@Suite("QuickLaunchEngine")
struct QuickLaunchEngineTests {
    private static func isRunningUnderThreadSanitizer() -> Bool {
        DispatchQueue.global(qos: .userInitiated).sync {
            Thread.callStackSymbols.contains { $0.localizedCaseInsensitiveContains("tsan") }
        }
    }
    private func makeIsolatedWorkspace(
        prefix: String,
        environment: [String: String] = [:]
    ) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-ql-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root, environment: environment))
    }

    @discardableResult
    private func createFakeAppBundle(
        in directory: URL,
        bundleFilename: String,
        displayName: String? = nil,
        bundleName: String? = nil,
        bundleID: String? = nil,
        shortVersion: String? = nil,
        bundleVersion: String? = nil
    ) throws -> URL {
        let appURL = directory.appendingPathComponent("\(bundleFilename).app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        var plistDict: [String: String] = [:]
        if let displayName { plistDict["CFBundleDisplayName"] = displayName }
        if let bundleName { plistDict["CFBundleName"] = bundleName }
        if let bundleID { plistDict["CFBundleIdentifier"] = bundleID }
        if let shortVersion { plistDict["CFBundleShortVersionString"] = shortVersion }
        if let bundleVersion { plistDict["CFBundleVersion"] = bundleVersion }

        if !plistDict.isEmpty {
            let plistData = try PropertyListEncoder().encode(plistDict)
            try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        }
        return appURL
    }

    // MARK: - 1. Locked Guardrail & App Bundle Scanning

    @Test("Keeps enableSpotlightAliasBackend permanently false (Phase 0 guardrail #7)")
    func spotlightAliasBackendLockedFalse() {
        #expect(QuickLaunchEngine.enableSpotlightAliasBackend == false)
    }

    @Test("Scans /Applications, HOMEBREW_CASK_OPTS --appdir, and ~/Applications reading Info.plist metadata")
    func scansAppDirectoriesAndInfoPlist() async throws {
        let customCaskDirRelative = "~/CustomCaskApps"
        let (root, paths) = try makeIsolatedWorkspace(
            prefix: "scan",
            environment: ["HOMEBREW_CASK_OPTS": "--appdir=\(customCaskDirRelative)"]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let systemApps = paths.defaultApplicationsDirectoryURL
        let caskApps = paths.homebrewCaskAppDirURL
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caskApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)

        try createFakeAppBundle(
            in: systemApps,
            bundleFilename: "CotEditor",
            displayName: "CotEditor",
            bundleID: "com.coteditor.CotEditor",
            shortVersion: "5.1.0"
        )
        try createFakeAppBundle(
            in: caskApps,
            bundleFilename: "Ghostty",
            bundleName: "Ghostty Terminal",
            bundleID: "com.mitchellh.ghostty",
            bundleVersion: "1001"
        )
        try createFakeAppBundle(
            in: userApps,
            bundleFilename: "NoPlistApp"
        )
        // Non-.app folder must be ignored.
        try FileManager.default.createDirectory(
            at: systemApps.appendingPathComponent("Utilities", isDirectory: true),
            withIntermediateDirectories: true
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: StateStore(databaseManager: dbManager),
            catalogStore: CatalogStore(databaseManager: dbManager)
        )

        let scanned = await engine.scanInstalledApplications()
        #expect(scanned.count == 3)

        let cot = try #require(scanned.first { $0.name == "CotEditor" })
        #expect(cot.bundleID == "com.coteditor.CotEditor")
        #expect(cot.version == "5.1.0")

        let ghostty = try #require(scanned.first { $0.name == "Ghostty Terminal" })
        #expect(ghostty.bundleID == "com.mitchellh.ghostty")
        #expect(ghostty.version == "1001")

        let noPlist = try #require(scanned.first { $0.name == "NoPlistApp" })
        #expect(noPlist.bundleID == nil)
        #expect(noPlist.version == nil)
    }

    // MARK: - 2. Denylist, Stop-Words & Alias Generation

    @Test("Enforces English stop-words and 2-3 letter POSIX/CLI command denylist during alias suggestion")
    func denylistAndAliasSuggestion() {
        let mustBlock = [
            "ls", "cd", "cp", "mv", "rm", "cat", "git", "ssh", "vim", "zsh",
            "man", "tar", "awk", "sed", "ps", "df", "du", "env", "pwd", "top",
            "vi", "sh", "cc", "ld", "ar", "as", "go", "jq", "fd", "rg", "bat",
            "eza", "brew", "vfox", "it", "in", "no", "to", "an", "ln", "ed",
        ]
        for token in mustBlock {
            #expect(QuickLaunchEngine.isReservedAlias(token) == true)
        }

        // Standard CamelCase multi-word app -> initials `ce`.
        #expect(QuickLaunchEngine.suggestAlias(forAppName: "CotEditor", existingAliases: []) == "ce")
        // Multi-word app -> `vsc`.
        #expect(QuickLaunchEngine.suggestAlias(forAppName: "Visual Studio Code", existingAliases: []) == "vsc")
        // LocalSend initials `ls` are blocked by POSIX denylist -> falls back cleanly to non-reserved candidate.
        let localSend = QuickLaunchEngine.suggestAlias(forAppName: "LocalSend", existingAliases: [])
        #expect(localSend != nil)
        #expect(localSend != "ls")
        #expect(localSend.map(QuickLaunchEngine.isReservedAlias) == false)

        // Notion prefix `no` is a stop-word -> must not suggest `no`.
        let notion = QuickLaunchEngine.suggestAlias(forAppName: "Notion", existingAliases: [])
        #expect(notion != nil)
        #expect(notion != "no")

        // Linear consonants `ln` are blocked -> must not suggest `ln`.
        let linear = QuickLaunchEngine.suggestAlias(forAppName: "Linear", existingAliases: [])
        #expect(linear != nil)
        #expect(linear != "ln")

        // Collision fallback when primary candidates are already taken.
        let taken: Set<String> = ["ce", "coe", "ced", "cdt", "cot", "cote"]
        let fallback = QuickLaunchEngine.suggestAlias(forAppName: "CotEditor", existingAliases: taken)
        #expect(fallback == "cot2")

        // Format validation.
        #expect(QuickLaunchEngine.isValidAliasFormat("ce") == true)
        #expect(QuickLaunchEngine.isValidAliasFormat("a") == false)
        #expect(QuickLaunchEngine.isValidAliasFormat("1app") == false)
        #expect(QuickLaunchEngine.isValidAliasFormat("bad;cmd") == false)
    }

    // MARK: - 3. CaskInventoryChanged Lifecycle, Manual Preservation & Shell Sync

    @Test(
        "Handles CaskInventoryChanged install/upgrade/uninstall, skips non-.app Casks, preserves manual aliases, and syncs shell.zsh"
    )
    func caskLifecycleAndShellSync() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "cask-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.defaultApplicationsDirectoryURL, withIntermediateDirectories: true)
        let cotURL = try createFakeAppBundle(
            in: paths.defaultApplicationsDirectoryURL,
            bundleFilename: "CotEditor",
            displayName: "CotEditor",
            bundleID: "com.coteditor.CotEditor",
            shortVersion: "5.0"
        )
        let manualAppURL = try createFakeAppBundle(
            in: paths.defaultApplicationsDirectoryURL,
            bundleFilename: "MyNotes",
            displayName: "MyNotes",
            bundleID: "com.example.mynotes"
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let shellStore = ShellConfigStore(
            paths: paths,
            commandRunner: StructuredPipeRunner(paths: paths),
            stateStore: stateStore
        )
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: stateStore,
            catalogStore: catalogStore,
            shellConfigStore: shellStore
        )

        // Seed a manual alias tied to the same caskToken to prove `.manual` aliases are strictly preserved!
        let manualPreserved = try await engine.createManualAlias(
            alias: "mycot",
            targetPath: cotURL.path,
            caskToken: "coteditor",
            syncTerminalFunc: true,
            syncShellConfig: false
        )
        _ = try await engine.createManualAlias(
            alias: "mn",
            targetPath: manualAppURL.path,
            syncTerminalFunc: true,
            syncShellConfig: false
        )

        // Populate installed_inventory: one standard `.app` Cask + one non-`.app` font Cask.
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.0",
                appPaths: [cotURL.path]
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "font-jetbrains-mono-nerd-font",
                tap: "homebrew/cask",
                installedVersion: "3.3",
                appPaths: []
            ),
        ])

        // 1. Install event via direct handler.
        let installEvent = CaskInventoryChanged(
            installedTokens: ["coteditor", "font-jetbrains-mono-nerd-font", "missing-token"]
        )
        let installSummary = try await engine.handleCaskInventoryChanged(installEvent, syncShellConfig: true)
        #expect(installSummary.created.count == 1)
        #expect(installSummary.created[0].alias == "ce")
        #expect(installSummary.created[0].origin == .autoCask)
        #expect(installSummary.skippedNonAppTokens == ["font-jetbrains-mono-nerd-font", "missing-token"])
        #expect(installSummary.shellSynced == true)

        let shellAfterInstall = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(shellAfterInstall.contains("function ce { open -a '\(cotURL.path)' \"$@\"; }"))
        #expect(shellAfterInstall.contains("function mycot { open -a '\(cotURL.path)' \"$@\"; }"))

        // 2. Upgrade event updates existing `.autoCask` alias in-place without duplicating.
        let upgradeSummary = try await engine.handleCaskInventoryChanged(
            CaskInventoryChanged(upgradedTokens: ["coteditor"]),
            syncShellConfig: true
        )
        #expect(upgradeSummary.created.isEmpty)
        #expect(upgradeSummary.updated.count == 1)
        #expect(upgradeSummary.updated[0].alias == "ce")

        // 3. Uninstall event via RackEventBus subscription removes `.autoCask` but preserves `.manual`!
        let eventBus = RackEventBus()
        let listener = await engine.startListening(to: eventBus, syncShellConfig: true)
        // Allow listener task to register subscription.
        while await eventBus.subscriberCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await eventBus.publish(.caskInventoryChanged(CaskInventoryChanged(uninstalledTokens: ["coteditor"])))
        await eventBus.finishAll()
        await listener.value

        let remainingAuto = try await engine.listAliases(origin: .autoCask)
        let remainingManual = try await engine.listAliases(origin: .manual)
        #expect(remainingAuto.isEmpty)
        #expect(remainingManual.map(\.id).contains(manualPreserved.id))
        #expect(remainingManual.count == 2)

        let shellAfterUninstall = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(!shellAfterUninstall.contains("function ce "))
        #expect(shellAfterUninstall.contains("function mycot "))
    }

    @Test("Prunes orphaned autoCask aliases when .app or Caskroom disappears while keeping manual aliases")
    func prunesOrphanedAutoCaskAliases() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "orphan-prune")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.defaultApplicationsDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.homebrewCaskroomURL, withIntermediateDirectories: true)

        let aliveApp = try createFakeAppBundle(in: paths.defaultApplicationsDirectoryURL, bundleFilename: "AliveApp")
        let caskGoneApp = try createFakeAppBundle(in: paths.defaultApplicationsDirectoryURL, bundleFilename: "CaskGone")
        try FileManager.default.createDirectory(
            at: paths.homebrewCaskroomURL.appendingPathComponent("aliveapp", isDirectory: true),
            withIntermediateDirectories: true
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: stateStore,
            catalogStore: CatalogStore(databaseManager: dbManager)
        )

        try stateStore.upsertLaunchAlias(
            LaunchAlias(alias: "aa", targetPath: aliveApp.path, caskToken: "aliveapp", origin: .autoCask)
        )
        try stateStore.upsertLaunchAlias(
            LaunchAlias(alias: "cg", targetPath: caskGoneApp.path, caskToken: "caskgone", origin: .autoCask)
        )
        try stateStore.upsertLaunchAlias(
            LaunchAlias(alias: "mg", targetPath: "/Applications/Missing.app", caskToken: "missing", origin: .autoCask)
        )
        try stateStore.upsertLaunchAlias(
            LaunchAlias(alias: "man", targetPath: "/Applications/MissingManual.app", origin: .manual)
        )

        let pruned = try await engine.pruneOrphanedAutoCaskAliases(syncShellConfig: false)
        #expect(Set(pruned.map(\.alias)) == ["cg", "mg"])

        let remaining = try await engine.listAliases()
        #expect(Set(remaining.map(\.alias)) == ["aa", "man"])
    }

    @Test("Manual alias CRUD validates reserved names, duplicates, updates, and deletions")
    func manualAliasCRUDAndValidation() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "crud")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: StateStore(databaseManager: dbManager),
            catalogStore: CatalogStore(databaseManager: dbManager)
        )

        #expect(try await engine.validateAlias("   ") == .empty)
        #expect(try await engine.validateAlias("1bad") == .invalidFormat)
        #expect(try await engine.validateAlias("git") == .reservedCommand("git"))

        let created = try await engine.createManualAlias(
            alias: "cot",
            targetPath: "/Applications/CotEditor.app",
            syncShellConfig: false
        )
        #expect(
            try await engine.validateAlias("cot") == .alreadyInUse(existingTargetPath: "/Applications/CotEditor.app"))
        #expect(try await engine.validateAlias("cot", excludingID: created.id) == nil)

        do {
            _ = try await engine.createManualAlias(
                alias: "ls", targetPath: "/Applications/X.app", syncShellConfig: false)
            Issue.record("Expected error for reserved command alias 'ls'.")
        } catch .shellSyntaxInvalid {
            // Expected.
        }

        let updated = try await engine.updateAlias(
            id: created.id,
            newAlias: "coted",
            enabled: true,
            syncTerminalFunc: false,
            syncShellConfig: false
        )
        #expect(updated.alias == "coted")
        #expect(updated.syncTerminalFunc == false)

        try await engine.deleteAlias(id: created.id, syncShellConfig: false)
        #expect(try await engine.listAliases().isEmpty)
    }

    // MARK: - 4. In-Memory Search Ranking & < 5 ms P95 Benchmark

    @Test("Ranks exact alias > alias prefix > app prefix > initials > substring > fuzzy")
    func searchRankingHierarchy() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "rank")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: StateStore(databaseManager: dbManager),
            catalogStore: CatalogStore(databaseManager: dbManager)
        )

        let apps = [
            InstalledAppRecord(
                name: "CotEditor", path: "/Applications/CotEditor.app", bundleID: "com.coteditor.CotEditor"),
            InstalledAppRecord(
                name: "CenterStage", path: "/Applications/CenterStage.app", bundleID: "com.example.center"),
            InstalledAppRecord(
                name: "Cloud Engine", path: "/Applications/Cloud Engine.app", bundleID: "com.example.cloudengine"),
            InstalledAppRecord(
                name: "Visual Studio Code", path: "/Applications/Visual Studio Code.app",
                bundleID: "com.microsoft.VSCode"),
            InstalledAppRecord(
                name: "Excel Viewer", path: "/Applications/Excel Viewer.app", bundleID: "com.example.excel"),
        ]
        let aliases = [
            LaunchAlias(alias: "ce", targetPath: "/Applications/CotEditor.app", origin: .autoCask),
            LaunchAlias(alias: "cent", targetPath: "/Applications/Excel Viewer.app", origin: .manual),
        ]

        await engine.loadIndex(apps: apps, aliases: aliases)

        // Query "ce":
        // 1. CotEditor (exactAlias "ce")
        // 2. Excel Viewer (aliasPrefix "cent")
        // 3. CenterStage (appNamePrefix "centerstage")
        // 4. Cloud Engine (appNameInitials "ce")
        let ceResults = await engine.search(query: "ce")
        #expect(ceResults.count >= 4)
        #expect(ceResults[0].app.name == "CotEditor")
        #expect(ceResults[0].matchTier == .exactAlias)
        #expect(ceResults[1].app.name == "Excel Viewer")
        #expect(ceResults[1].matchTier == .aliasPrefix)
        #expect(ceResults[2].app.name == "CenterStage")
        #expect(ceResults[2].matchTier == .appNamePrefix)
        #expect(ceResults[3].app.name == "Cloud Engine")
        #expect(ceResults[3].matchTier == .appNameInitials)

        // Initials query "vsc" -> Visual Studio Code.
        let vscResults = await engine.search(query: "vsc")
        #expect(vscResults.first?.app.name == "Visual Studio Code")
        #expect(vscResults.first?.matchTier == .appNameInitials)

        // Substring query "studio" -> Visual Studio Code (word prefix) & "microsoft" -> bundleID substring.
        let bundleResults = await engine.search(query: "microsoft")
        #expect(bundleResults.first?.app.name == "Visual Studio Code")
        #expect(bundleResults.first?.matchTier == .appNameSubstring)

        // Fuzzy subsequence query "cted" -> CotEditor.
        let fuzzyResults = await engine.search(query: "cted")
        #expect(fuzzyResults.first?.app.name == "CotEditor")
        #expect(fuzzyResults.first?.matchTier == .appNameFuzzy)

        // Empty query returns aliased apps first.
        let defaultResults = await engine.search(query: "", limit: 3)
        #expect(defaultResults.count == 3)
        #expect(defaultResults[0].app.name == "CotEditor")
        #expect(defaultResults[0].matchTier == .defaultOrder)
    }

    @Test("In-memory search achieves P95 < 5 ms over realistic 150-app and 60-alias inventory")
    func searchPerformanceP95Under5ms() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "bench")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: StateStore(databaseManager: dbManager),
            catalogStore: CatalogStore(databaseManager: dbManager)
        )

        var apps: [InstalledAppRecord] = [
            InstalledAppRecord(
                name: "CotEditor", path: "/Applications/CotEditor.app", bundleID: "com.coteditor.CotEditor"),
            InstalledAppRecord(
                name: "DataGrip", path: "/Applications/DataGrip.app", bundleID: "com.jetbrains.datagrip"),
            InstalledAppRecord(
                name: "Visual Studio Code", path: "/Applications/Visual Studio Code.app",
                bundleID: "com.microsoft.VSCode"),
            InstalledAppRecord(name: "Ghostty", path: "/Applications/Ghostty.app", bundleID: "com.mitchellh.ghostty"),
            InstalledAppRecord(name: "Obsidian", path: "/Applications/Obsidian.app", bundleID: "md.obsidian"),
        ]
        var aliases: [LaunchAlias] = [
            LaunchAlias(alias: "ce", targetPath: "/Applications/CotEditor.app", origin: .autoCask),
            LaunchAlias(alias: "dg", targetPath: "/Applications/DataGrip.app", origin: .autoCask),
            LaunchAlias(alias: "vsc", targetPath: "/Applications/Visual Studio Code.app", origin: .autoCask),
            LaunchAlias(alias: "gho", targetPath: "/Applications/Ghostty.app", origin: .autoCask),
            LaunchAlias(alias: "ob", targetPath: "/Applications/Obsidian.app", origin: .autoCask),
        ]

        for idx in 1...145 {
            let name = "DevTool Studio \(idx) Pro"
            let path = "/Applications/DevToolStudio\(idx).app"
            apps.append(InstalledAppRecord(name: name, path: path, bundleID: "com.vendor.devtool\(idx)"))
            if idx <= 55 {
                aliases.append(LaunchAlias(alias: "dt\(idx)", targetPath: path, origin: .autoCask))
            }
        }

        await engine.loadIndex(apps: apps, aliases: aliases)
        let index = await engine.currentIndex()
        #expect(index.appCount == 150)

        let queries = [
            "ce", "dg", "vsc", "gho", "ob", "dt12", "dt4", "cot", "visual", "studio",
            "pro", "jetbrains", "cted", "dev", "tool", "ghost", "obs", "data", "dt55", "",
        ]

        // Warm-up pass.
        for q in queries {
            _ = index.search(query: q, limit: 20)
        }

        let clock = ContinuousClock()
        var samplesMS: [Double] = []
        samplesMS.reserveCapacity(200)

        for iteration in 0..<200 {
            let query = queries[iteration % queries.count]
            let start = clock.now
            let results = index.search(query: query, limit: 20)
            let elapsed = start.duration(to: clock.now)
            #expect(!results.isEmpty)

            let (seconds, attoseconds) = elapsed.components
            let millis = Double(seconds) * 1_000.0 + Double(attoseconds) / 1_000_000_000_000_000.0
            samplesMS.append(millis)
        }

        samplesMS.sort()
        let p50MS = samplesMS[samplesMS.count / 2]
        let p95Index = min(samplesMS.count - 1, Int(Double(samplesMS.count) * 0.95))
        let p95MS = samplesMS[p95Index]
        let maxMS = samplesMS.last ?? 0
        let formattedP50 = p50MS.formatted(.number.precision(.fractionLength(3)))
        let formattedP95 = p95MS.formatted(.number.precision(.fractionLength(3)))
        let formattedMax = maxMS.formatted(.number.precision(.fractionLength(3)))
        let isTSan = Self.isRunningUnderThreadSanitizer()
        let maxP95MS = isTSan ? 50.0 : 5.0
        let summary =
            "[Benchmark] QuickLaunchEngine 150 apps + 60 aliases x 200 queries: "
            + "P50=\(formattedP50) ms, P95=\(formattedP95) ms, max=\(formattedMax) ms "
            + "(bound=\(maxP95MS) ms, tsan=\(isTSan))\n"
        FileHandle.standardError.write(Data(summary.utf8))
        #expect(p95MS < maxP95MS, "QuickLaunchEngine search P95 was \(formattedP95) ms (limit < \(maxP95MS) ms)")
    }

    // MARK: - 5. Upgrade Reconciliation, Pending Shell Sync Recovery & Concurrent Serialization

    @Test("Reconciles renamed/moved Cask apps by bundleID or single-app rename and prunes retired apps")
    func reconcilesRenamedAndRetiredCaskAppsOnUpgrade() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "upgrade-reconcile")
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = paths.defaultApplicationsDirectoryURL
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let oldEditor = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "OldEditor",
            displayName: "OldEditor",
            bundleID: "com.example.editor"
        )
        let helperApp = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "EditorHelper",
            displayName: "EditorHelper",
            bundleID: "com.example.editor.helper"
        )
        let singleOldApp = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "SoloToolOld"
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let engine = QuickLaunchEngine(paths: paths, stateStore: stateStore, catalogStore: catalogStore)

        // Manual alias tied to the same caskToken must never be pruned or modified.
        let manualAlias = try await engine.createManualAlias(
            alias: "myed",
            targetPath: oldEditor.path,
            caskToken: "editor-suite",
            syncShellConfig: false
        )

        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "editor-suite",
                tap: "homebrew/cask",
                installedVersion: "1.0",
                appPaths: [oldEditor.path, helperApp.path]
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "solo-tool",
                tap: "homebrew/cask",
                installedVersion: "1.0",
                appPaths: [singleOldApp.path]
            ),
        ])

        let initial = try await engine.handleCaskInventoryChanged(
            CaskInventoryChanged(installedTokens: ["editor-suite", "solo-tool"]),
            syncShellConfig: false
        )
        #expect(initial.created.count == 3)

        // Customize the OldEditor autoCask alias (rename + disable syncTerminalFunc) to verify settings survive upgrade!
        let oldEditorAlias = try #require(initial.created.first { $0.targetPath == oldEditor.path })
        let customized = try await engine.updateAlias(
            id: oldEditorAlias.id,
            newAlias: "edcustom",
            enabled: true,
            syncTerminalFunc: false,
            syncShellConfig: false
        )
        let soloAlias = try #require(initial.created.first { $0.caskToken == "solo-tool" })

        // Upgrade: OldEditor -> NewEditor (same bundleID), EditorHelper dropped; SoloToolOld -> SoloToolNew (no bundleID).
        let newEditor = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "NewEditor",
            displayName: "NewEditor",
            bundleID: "com.example.editor"
        )
        let singleNewApp = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "SoloToolNew"
        )
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "editor-suite",
                tap: "homebrew/cask",
                installedVersion: "2.0",
                appPaths: [newEditor.path]
            ),
            InstalledInventoryRecord(
                kind: .cask,
                token: "solo-tool",
                tap: "homebrew/cask",
                installedVersion: "2.0",
                appPaths: [singleNewApp.path]
            ),
        ])

        let upgraded = try await engine.handleCaskInventoryChanged(
            CaskInventoryChanged(upgradedTokens: ["editor-suite", "solo-tool"]),
            syncShellConfig: false
        )
        #expect(upgraded.created.isEmpty)
        #expect(upgraded.removed.count == 1)
        #expect(upgraded.removed[0].targetPath == helperApp.path)

        let autoAfter = try await engine.listAliases(origin: .autoCask)
        #expect(autoAfter.count == 2)

        let reconciledEditor = try #require(autoAfter.first { $0.id == customized.id })
        #expect(reconciledEditor.alias == "edcustom")
        #expect(reconciledEditor.syncTerminalFunc == false)
        #expect(reconciledEditor.targetPath == newEditor.path)

        let reconciledSolo = try #require(autoAfter.first { $0.id == soloAlias.id })
        #expect(reconciledSolo.alias == soloAlias.alias)
        #expect(reconciledSolo.targetPath == singleNewApp.path)

        // Upgrading a Cask that drops ALL `.app` artifacts prunes its remaining `.autoCask` aliases while keeping `.manual`.
        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "editor-suite",
                tap: "homebrew/cask",
                installedVersion: "3.0",
                appPaths: []
            )
        ])
        let droppedApps = try await engine.handleCaskInventoryChanged(
            CaskInventoryChanged(upgradedTokens: ["editor-suite"]),
            syncShellConfig: false
        )
        #expect(droppedApps.removed.map(\.id) == [customized.id])
        #expect(droppedApps.skippedNonAppTokens == ["editor-suite"])
        let remainingManual = try await engine.listAliases(origin: .manual)
        #expect(remainingManual.map(\.id) == [manualAlias.id])
    }

    @Test(
        "Tracks pending shell sync on transient failure and retries cleanly on replay even when DB rows already match")
    func retriesPendingShellSyncAfterFailure() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "pending-sync")
        defer { try? FileManager.default.removeItem(at: root) }

        actor ToggleRunner: CommandRunning {
            var shouldFail = true

            func setShouldFail(_ value: Bool) {
                shouldFail = value
            }

            func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
                if shouldFail {
                    throw .commandFailed(command: spec.executablePath, exitCode: 127, stderrSummary: "transient fail")
                }
                return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            }
        }

        let appsDir = paths.defaultApplicationsDirectoryURL
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        let cotURL = try createFakeAppBundle(
            in: appsDir,
            bundleFilename: "CotEditor",
            displayName: "CotEditor",
            bundleID: "com.coteditor.CotEditor"
        )

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let toggleRunner = ToggleRunner()
        let shellStore = ShellConfigStore(paths: paths, commandRunner: toggleRunner, stateStore: stateStore)
        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: stateStore,
            catalogStore: catalogStore,
            shellConfigStore: shellStore
        )

        try catalogStore.replaceInstalledInventory([
            InstalledInventoryRecord(
                kind: .cask,
                token: "coteditor",
                tap: "homebrew/cask",
                installedVersion: "5.0",
                appPaths: [cotURL.path]
            )
        ])

        // 1. Install succeeds in DB, then shell sync fails -> pendingShellSync remains true!
        do {
            _ = try await engine.handleCaskInventoryChanged(
                CaskInventoryChanged(installedTokens: ["coteditor"]),
                syncShellConfig: true
            )
            Issue.record("Expected transient shell sync error.")
        } catch .commandFailed {
            // Expected.
        }
        #expect(await engine.hasPendingShellSync == true)
        #expect(!FileManager.default.fileExists(atPath: paths.managedShellFileURL.path))

        // 2. Flip runner healthy and replay an event whose DB mutation is now a no-op -> pending sync flushes!
        await toggleRunner.setShouldFail(false)
        let replay = try await engine.handleCaskInventoryChanged(
            CaskInventoryChanged(uninstalledTokens: ["already-gone"]),
            syncShellConfig: true
        )
        #expect(replay.shellSynced == true)
        #expect(await engine.hasPendingShellSync == false)
        let syncedShell = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(syncedShell.contains("function ce "))

        // 3. Uninstall fails during shell sync -> replaying pruneOrphanedAutoCaskAliases flushes pending sync!
        await toggleRunner.setShouldFail(true)
        do {
            _ = try await engine.handleCaskInventoryChanged(
                CaskInventoryChanged(uninstalledTokens: ["coteditor"]),
                syncShellConfig: true
            )
            Issue.record("Expected transient shell sync error on uninstall.")
        } catch .commandFailed {
            // Expected.
        }
        #expect(await engine.hasPendingShellSync == true)

        await toggleRunner.setShouldFail(false)
        _ = try await engine.pruneOrphanedAutoCaskAliases(syncShellConfig: true)
        #expect(await engine.hasPendingShellSync == false)
        let shellAfterFlush = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(!shellAfterFlush.contains("function ce "))

        // 4. Explicit `retryPendingShellSync()` clears `hasPendingShellSync` only when write succeeds.
        await toggleRunner.setShouldFail(true)
        do {
            _ = try await engine.createManualAlias(
                alias: "cot",
                targetPath: cotURL.path,
                syncTerminalFunc: true,
                syncShellConfig: true
            )
            Issue.record("Expected transient shell sync failure on createManualAlias.")
        } catch .commandFailed {
            // Expected.
        }
        #expect(await engine.hasPendingShellSync == true)

        do {
            _ = try await engine.retryPendingShellSync()
            Issue.record("Expected retryPendingShellSync to fail while runner is failing.")
        } catch .commandFailed {
            // Expected.
        }
        #expect(await engine.hasPendingShellSync == true)

        await toggleRunner.setShouldFail(false)
        let synced = try await engine.retryPendingShellSync()
        #expect(synced == true)
        #expect(await engine.hasPendingShellSync == false)
        let shellAfterRetry = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(shellAfterRetry.contains("function cot "))

        // 5. Engine without ShellConfigStore returns false and clears pending flag cleanly.
        let headlessEngine = QuickLaunchEngine(paths: paths, stateStore: stateStore, catalogStore: catalogStore)
        #expect(try await headlessEngine.retryPendingShellSync() == false)
        #expect(await headlessEngine.hasPendingShellSync == false)
    }
}

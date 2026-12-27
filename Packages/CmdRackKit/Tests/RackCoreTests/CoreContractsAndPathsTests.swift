import Foundation
import RackCore
import Testing

@Suite("Core Contracts, RackError i18n, and AppPaths")
struct CoreContractsAndPathsTests {
    // MARK: - RackError Tri-Lingual Localization & Exit Codes

    private static var allSampleErrors: [RackError] {
        [
            .brewNotInstalled,
            .vfoxNotInstalled,
            .cltNotInstalled,
            .engineBusy(engine: "brew", activeTask: "install jq"),
            .sudoRequired(package: "docker"),
            .proxyProtocolUnsupported(scheme: "socks5", target: "vfox"),
            .shellSyntaxInvalid(stderr: "parse error near `}'"),
            .configSymlinkDetected(path: "~/.zshrc", target: "~/dotfiles/.zshrc"),
            .invalidEnvVarName(name: "1BAD"),
            .forbiddenEnvVarOverwrite(name: "PATH"),
            .pkgSignatureInvalid(detail: "team ID mismatch"),
            .brewPrefixNotWritable(path: "/opt/homebrew"),
            .vfoxPluginNotInstalled(plugin: "nodejs"),
            .planNotFoundOrExpired(planID: "00000000-0000-4000-8000-000000000000"),
            .invalidPlanID(raw: "../evil"),
            .rateLimited(source: "github", retryAfter: 60),
            .rateLimited(source: "github", retryAfter: nil),
            .jsonDecodeFailed(source: "brew info", detail: "missing key"),
            .invalidAppInstallLocation(currentPath: "/Volumes/CmdRack/CmdRack.app"),
            .ioError(path: "/tmp/test", detail: "Permission denied"),
            .databaseError(detail: "database is locked"),
            .networkError(detail: "timed out"),
            .commandFailed(command: "brew doctor", exitCode: 2, stderrSummary: "broken"),
        ]
    }

    @Test("All 22 RackError cases have unique machine codes, exit codes, and complete tri-lingual strings")
    func rackErrorTriLingualCoverage() {
        let errors = Self.allSampleErrors
        let enLocale = Locale(identifier: "en")
        let zhHansLocale = Locale(identifier: "zh-Hans")
        let zhHantLocale = Locale(identifier: "zh-Hant")

        var seenCodes: Set<String> = []
        for error in errors {
            #expect(!error.code.isEmpty)
            #expect(error.code == error.code.lowercased())

            let enDesc = error.localizedDescription(locale: enLocale)
            let hansDesc = error.localizedDescription(locale: zhHansLocale)
            let hantDesc = error.localizedDescription(locale: zhHantLocale)

            let enRec = error.localizedRecoverySuggestion(locale: enLocale)
            let hansRec = error.localizedRecoverySuggestion(locale: zhHansLocale)
            let hantRec = error.localizedRecoverySuggestion(locale: zhHantLocale)

            for text in [enDesc, hansDesc, hantDesc, enRec, hansRec, hantRec] {
                #expect(!text.isEmpty)
                #expect(!text.contains("%@"))
                #expect(!text.contains("%1$@"))
                #expect(!text.contains("%2$@"))
                #expect(!text.contains("%lld"))
                #expect(!text.contains("%2$d"))
            }

            #expect(enDesc != hansDesc)
            #expect(enDesc != hantDesc)
            #expect(enRec != hansRec)
            #expect(enRec != hantRec)

            seenCodes.insert(error.code)
        }

        // 22 distinct error codes (rateLimited appears twice: with & without retryAfter).
        #expect(seenCodes.count == 22)

        #expect(RackError.brewNotInstalled.cliExitCode == .dependencyMissing)
        #expect(RackError.vfoxPluginNotInstalled(plugin: "nodejs").cliExitCode == .dependencyMissing)
        #expect(RackError.invalidPlanID(raw: "bad").cliExitCode == .validationError)
        #expect(RackError.forbiddenEnvVarOverwrite(name: "PATH").cliExitCode == .validationError)
        #expect(RackError.proxyProtocolUnsupported(scheme: "socks5", target: "vfox").cliExitCode == .validationError)
        #expect(RackError.databaseError(detail: "err").cliExitCode == .generalError)
        let cmdErr = RackError.commandFailed(command: "brew", exitCode: 1, stderrSummary: "err")
        #expect(cmdErr.cliExitCode == .generalError)
    }

    // MARK: - DomainModels, ActionPlan, and ResponseBudgetEnforcer

    @Test("VfoxAvailableVersionDTO decodes real Phase 0 plugin shapes (null, empty array, populated)")
    func vfoxAvailableDTODecoding() throws {
        let json = """
            [
              {"version": "22.14.0", "note": "LTS", "addition": [{"name": "npm", "version": "10.9.2", "headers": {"Accept": "*/*"}, "sha256": "abc"}]},
              {"version": "3.13.2", "note": null, "addition": null},
              {"version": "1.85.0", "note": "", "addition": []}
            ]
            """
        let decoded = try JSONDecoder().decode([VfoxAvailableVersionDTO].self, from: Data(json.utf8))
        #expect(decoded.count == 3)
        #expect(decoded[0].version == "22.14.0")
        #expect(decoded[0].addition?.first?.name == "npm")
        #expect(decoded[0].addition?.first?.headers?["Accept"] == "*/*")
        #expect(decoded[1].addition == nil)
        #expect(decoded[2].addition == [])
    }

    @Test("PlanOperation.isValidTarget accepts valid package tokens and blocks injection payloads")
    func planOperationTargetValidation() {
        let validTargets = [
            "jq",
            "visual-studio-code",
            "python@3.13",
            "c++",
            "homebrew/core/openssl@3",
            "openjdk@21",
            "node:22.14.0",
            "font-jetbrains-mono-nerd-font",
        ]
        for target in validTargets {
            #expect(PlanOperation.isValidTarget(target) == true)
        }

        let invalidTargets = [
            "",
            "--force",
            "-v",
            "../etc/passwd",
            "jq; rm -rf /",
            "jq && id",
            "two words",
            "bad$var",
            "bad`cmd`",
            String(repeating: "a", count: 129),
        ]
        for target in invalidTargets {
            #expect(PlanOperation.isValidTarget(target) == false)
        }
    }

    @Test("ActionPlan round-trips ISO-8601 JSON, generates deep link, and checks TTL expiry")
    func actionPlanRoundTripAndTTL() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let planID = UUID()
        let plan = ActionPlan(
            planID: planID,
            createdAt: now,
            source: .mcp,
            operations: [
                PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
                PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula),
                PlanOperation(engine: .brew, action: .install, target: "coteditor", packageKind: .cask),
            ]
        )

        #expect(plan.schemaVersion == 1)
        #expect(plan.deepLinkString == "cmdrack://review-plan/\(planID.uuidString.lowercased())")
        #expect(plan.isExpired(at: now.addingTimeInterval(1799)) == false)
        #expect(plan.isExpired(at: now.addingTimeInterval(1801)) == true)

        let data = try ActionPlan.makeJSONEncoder().encode(plan)
        let decoded = try ActionPlan.makeJSONDecoder().decode(ActionPlan.self, from: data)
        #expect(decoded == plan)
        #expect(decoded.operations[0].packageKind == nil)
        #expect(decoded.operations[1].packageKind == .formula)
        #expect(decoded.operations[2].packageKind == .cask)

        // Legacy ActionPlan JSON without `package_kind` remains backwards-compatible.
        let legacyJSON = #"{"engine":"brew","action":"install","target":"jq"}"#
        let legacyOp = try ActionPlan.makeJSONDecoder().decode(PlanOperation.self, from: Data(legacyJSON.utf8))
        #expect(legacyOp == PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: nil))
    }

    @Test("ResponseBudgetEnforcer enforces <= 8 KB valid JSON and sets truncated flag")
    func responseBudgetEnforcement() throws {
        struct Item: Codable, Sendable, Equatable {
            let name: String
            let desc: String
        }
        struct Wrapper: Codable, Sendable, Equatable {
            let items: [Item]
        }

        let smallItems = [Item(name: "jq", desc: "Lightweight JSON processor")]
        let smallData = try ResponseBudgetEnforcer.encodeListWithinBudget(items: smallItems) {
            Wrapper(items: $0)
        }
        let smallEnvelope = try ActionPlan.makeJSONDecoder()
            .decode(CLIResponseEnvelope<Wrapper>.self, from: smallData)
        #expect(smallData.count <= ResponseBudgetEnforcer.maxResponseBytes)
        #expect(smallEnvelope.ok == true)
        #expect(smallEnvelope.truncated == false)
        #expect(smallEnvelope.data?.items.count == 1)

        let largeItems = (0..<120).map { idx in
            Item(
                name: "package-\(idx)",
                desc: String(repeating: "description-text-", count: 10)
            )
        }
        let budgetedData = try ResponseBudgetEnforcer.encodeListWithinBudget(items: largeItems) {
            Wrapper(items: $0)
        }
        #expect(budgetedData.count <= ResponseBudgetEnforcer.maxResponseBytes)
        let budgetedEnvelope = try ActionPlan.makeJSONDecoder()
            .decode(CLIResponseEnvelope<Wrapper>.self, from: budgetedData)
        #expect(budgetedEnvelope.ok == true)
        #expect(budgetedEnvelope.truncated == true)
        let retainedCount = budgetedEnvelope.data?.items.count ?? 0
        #expect(retainedCount > 0)
        #expect(retainedCount < largeItems.count)
    }

    @Test("VfoxVersionsCacheRecord computes deterministic cache key and 12h freshness")
    func vfoxVersionsCacheFreshness() {
        let key = VfoxVersionsCacheRecord.makeCacheKey(
            pluginName: "nodejs",
            pluginFingerprint: "sha256:1234",
            registryURL: "https://example.com/index.json"
        )
        #expect(key == "nodejs|sha256:1234|https://example.com/index.json")

        let fetchedAt = Date(timeIntervalSince1970: 1_797_000_000)
        let record = VfoxVersionsCacheRecord(
            cacheKey: key,
            pluginName: "nodejs",
            versions: [VfoxAvailableVersionDTO(version: "22.14.0")],
            fetchedAt: fetchedAt
        )
        #expect(record.isFresh(at: fetchedAt.addingTimeInterval(43199)) == true)
        #expect(record.isFresh(at: fetchedAt.addingTimeInterval(43201)) == false)
    }

    // MARK: - AppPaths Resolution & Precedence

    @Test("AppPaths keeps managed shell.zsh and vfox config.yaml fixed while respecting XDG/VFOX_HOME/ZDOTDIR")
    func appPathsEnvPrecedence() {
        let root = URL(fileURLWithPath: "/tmp/cmdrack-test-home", isDirectory: true)
        let customEnv: [String: String] = [
            "XDG_CONFIG_HOME": "~/custom-xdg",
            "VFOX_HOME": "~/custom-vfox-home",
            "ZDOTDIR": "~/custom-zsh",
            "HOMEBREW_CASK_OPTS": "--no-quarantine --appdir=\"~/My Apps\"",
        ]
        let paths = AppPaths.isolated(root: root, environment: customEnv)

        // Managed shell.zsh MUST NOT drift with XDG_CONFIG_HOME.
        #expect(paths.managedShellFileURL.path == "/tmp/cmdrack-test-home/.config/cmdrack/shell.zsh")

        // vfox config.yaml stays under $HOME/.vfox/, while VFOX_HOME moves plugin/.
        #expect(paths.vfoxConfigFileURL.path == "/tmp/cmdrack-test-home/.vfox/config.yaml")
        #expect(paths.vfoxPluginsDirURL.path == "/tmp/cmdrack-test-home/custom-vfox-home/plugin")
        #expect(paths.vfoxSDKsDirURL().path == "/tmp/cmdrack-test-home/.vfox/sdks")
        #expect(paths.vfoxSDKsDirURL(configuredSDKPath: "~/custom-sdks").path == "/tmp/cmdrack-test-home/custom-sdks")

        // brew.env follows Homebrew 7.x bin/brew order:
        // XDG_CONFIG_HOME/homebrew -> HOMEBREW_XDG_CONFIG_HOME/homebrew -> ~/.homebrew
        // (HOMEBREW_USER_CONFIG_HOME is overwritten by bin/brew and ignored as input).
        #expect(paths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/custom-xdg/homebrew/brew.env")
        #expect(paths.authoritativeBrewUserConfigDirURL.path == "/tmp/cmdrack-test-home/custom-xdg/homebrew")
        #expect(paths.brewTrustJSONURL.path == "/tmp/cmdrack-test-home/custom-xdg/homebrew/trust.json")
        #expect(paths.brewServicesEnvDirURL.path == "/tmp/cmdrack-test-home/custom-xdg/homebrew/services")

        let xdgWithIgnoredUserCfg = AppPaths.isolated(
            root: root,
            environment: [
                "HOMEBREW_USER_CONFIG_HOME": "~/ignored-user-cfg",
                "HOMEBREW_XDG_CONFIG_HOME": "~/hb-xdg",
                "XDG_CONFIG_HOME": "~/custom-xdg",
            ]
        )
        #expect(
            xdgWithIgnoredUserCfg.authoritativeBrewEnvURL.path
                == "/tmp/cmdrack-test-home/custom-xdg/homebrew/brew.env"
        )

        let hbXdgPaths = AppPaths.isolated(
            root: root,
            environment: [
                "HOMEBREW_USER_CONFIG_HOME": "~/ignored-user-cfg",
                "HOMEBREW_XDG_CONFIG_HOME": "~/hb-xdg",
            ]
        )
        #expect(hbXdgPaths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/hb-xdg/homebrew/brew.env")

        // Default brew.env when neither XDG_CONFIG_HOME nor HOMEBREW_XDG_CONFIG_HOME is set.
        let defaultPaths = AppPaths.isolated(root: root)
        #expect(defaultPaths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/.homebrew/brew.env")
        #expect(defaultPaths.vfoxPluginsDirURL.path == "/tmp/cmdrack-test-home/.vfox/plugin")
        #expect(defaultPaths.targetZshrcURL.path == "/tmp/cmdrack-test-home/.zshrc")

        // ZDOTDIR and HOMEBREW_CASK_OPTS --appdir.
        #expect(paths.targetZshrcURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zshrc")
        #expect(paths.targetZprofileURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zprofile")
        #expect(paths.targetZshenvURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zshenv")
        #expect(paths.homebrewCaskAppDirURL.path == "/tmp/cmdrack-test-home/My Apps")

        // Split `--appdir /CustomApps` is ignored by Homebrew 7.x; falls back to default.
        let splitOptPaths = AppPaths.isolated(root: root, environment: ["HOMEBREW_CASK_OPTS": "--appdir /CustomApps"])
        #expect(splitOptPaths.homebrewCaskAppDirURL.path == "/tmp/cmdrack-test-home/Applications")

        // Repeated `--appdir=` assignments honor the last one (matching Ruby Hash conversion).
        let repeatedOptPaths = AppPaths.isolated(
            root: root,
            environment: ["HOMEBREW_CASK_OPTS": "--appdir=/tmp/One --appdir=/tmp/Two"]
        )
        #expect(repeatedOptPaths.homebrewCaskAppDirURL.path == "/tmp/Two")

        // Backslash-escaped spaces (Shellwords.shellsplit) and escaped quotes in double quotes.
        let escapedOptPaths = AppPaths.isolated(
            root: root,
            environment: ["HOMEBREW_CASK_OPTS": #"--appdir=/tmp/My\ Apps"#]
        )
        #expect(escapedOptPaths.homebrewCaskAppDirURL.path == "/tmp/My Apps")

        let doubleQuotedEscapes = AppPaths.isolated(
            root: root,
            environment: ["HOMEBREW_CASK_OPTS": #"--appdir="/tmp/Dir\\With\"Quote""#]
        )
        #expect(doubleQuotedEscapes.homebrewCaskAppDirURL.path == #"/tmp/Dir\With"Quote"#)
    }

    @Test("resolveHostAppBundleURL and isSupportedAppInstallLocation validate /Applications and ~/Applications")
    func hostAppBundleValidation() {
        let root = URL(fileURLWithPath: "/tmp/cmdrack-home", isDirectory: true)
        let paths = AppPaths.isolated(root: root)

        let embeddedCLI = URL(fileURLWithPath: "/Applications/CmdRack.app/Contents/Helpers/cmdrack")
        let resolvedBundle = AppPaths.resolveHostAppBundleURL(from: embeddedCLI)
        #expect(resolvedBundle?.path == "/Applications/CmdRack.app")
        #expect(resolvedBundle.map { paths.isSupportedAppInstallLocation($0) } == true)
        #expect(
            resolvedBundle.map { AppPaths.embeddedCLIExecutableURL(inAppBundle: $0).path }
                == "/Applications/CmdRack.app/Contents/Helpers/cmdrack"
        )

        let guiExecutable = URL(fileURLWithPath: "/Applications/CmdRack.app/Contents/MacOS/CmdRack")
        #expect(AppPaths.resolveHostAppBundleURL(from: guiExecutable)?.path == "/Applications/CmdRack.app")

        let userBundle = URL(fileURLWithPath: "/tmp/cmdrack-home/Applications/CmdRack.app")
        #expect(paths.isSupportedAppInstallLocation(userBundle) == true)
        #expect(
            AppPaths.embeddedCLIExecutableURL(inAppBundle: userBundle).path
                == "/tmp/cmdrack-home/Applications/CmdRack.app/Contents/Helpers/cmdrack"
        )

        let dmgBundle = URL(fileURLWithPath: "/Volumes/CmdRack/CmdRack.app")
        #expect(paths.isSupportedAppInstallLocation(dmgBundle) == false)

        let translocationBundle = URL(
            fileURLWithPath: "/private/var/folders/xx/AppTranslocation/UUID/d/CmdRack.app"
        )
        #expect(paths.isSupportedAppInstallLocation(translocationBundle) == false)

        let randomCLI = URL(fileURLWithPath: "/opt/homebrew/bin/cmdrack")
        #expect(AppPaths.resolveHostAppBundleURL(from: randomCLI) == nil)
        #expect(
            AppPaths.resolveHostAppBundleURL(
                from: URL(fileURLWithPath: "/Applications/CmdRack.app/Wrong/Helpers/cmdrack")) == nil)
        #expect(
            AppPaths.resolveHostAppBundleURL(
                from: URL(fileURLWithPath: "/Applications/NotABundle/Contents/Helpers/cmdrack")) == nil)
        #expect(paths.isSupportedAppInstallLocation(URL(fileURLWithPath: "/Applications/PlainFolder")) == false)
    }

    @Test("AppPaths exposes complete managed, native engine, and tilde expansion paths")
    func appPathsCompleteSurface() {
        let livePaths = AppPaths.live(environment: [:])
        #expect(livePaths.homebrewPrefixURL.path == AppPaths.defaultHomebrewPrefix)

        let root = URL(fileURLWithPath: "/tmp/cmdrack-surface", isDirectory: true)
        let customPrefixPaths = AppPaths(
            homeDirectoryURL: root,
            environment: [
                "HOMEBREW_PREFIX": "~/custom-brew",
                "HOMEBREW_CASK_OPTS": "--appdir='~/Single Quoted' --no-quarantine",
            ]
        )
        #expect(customPrefixPaths.homebrewPrefixURL.path == "/tmp/cmdrack-surface/custom-brew")
        #expect(customPrefixPaths.homebrewExecutableURL.path == "/tmp/cmdrack-surface/custom-brew/bin/brew")
        #expect(customPrefixPaths.homebrewCellarURL.path == "/tmp/cmdrack-surface/custom-brew/Cellar")
        #expect(customPrefixPaths.homebrewCaskroomURL.path == "/tmp/cmdrack-surface/custom-brew/Caskroom")
        #expect(customPrefixPaths.homebrewLocksDirURL.path == "/tmp/cmdrack-surface/custom-brew/var/homebrew/locks")
        #expect(customPrefixPaths.vfoxExecutableURL.path == "/tmp/cmdrack-surface/custom-brew/bin/vfox")
        #expect(customPrefixPaths.homebrewCaskAppDirURL.path == "/tmp/cmdrack-surface/Single Quoted")
        #expect(customPrefixPaths.systemBrewEnvURLs.count == 2)
        #expect(customPrefixPaths.systemBrewEnvURLs[0].path == "/etc/homebrew/brew.env")
        #expect(customPrefixPaths.systemBrewEnvURLs[1].path == "/tmp/cmdrack-surface/custom-brew/etc/homebrew/brew.env")

        let isolated = AppPaths.isolated(
            root: root,
            environment: ["HOMEBREW_PREFIX": "~/iso-brew", "HOMEBREW_CASK_OPTS": "--appdir="]
        )
        #expect(isolated.homebrewPrefixURL.path == "/tmp/cmdrack-surface/iso-brew")
        #expect(isolated.homebrewCaskAppDirURL.path == "/tmp/cmdrack-surface/Applications")
        // Isolated layout must keep system brew.env rooted inside `root` (never host `/etc`).
        #expect(isolated.systemBrewEnvURLs[0].path == "/tmp/cmdrack-surface/etc/homebrew/brew.env")
        #expect(isolated.systemBrewEnvURLs[1].path == "/tmp/cmdrack-surface/iso-brew/etc/homebrew/brew.env")
        #expect(isolated.stateDBURL.path == "/tmp/cmdrack-surface/Library/Application Support/CmdRack/state.db")
        #expect(isolated.plansDirURL.path == "/tmp/cmdrack-surface/Library/Application Support/CmdRack/plans")
        #expect(isolated.backupsDirURL.path == "/tmp/cmdrack-surface/Library/Application Support/CmdRack/backups")
        #expect(isolated.catalogDBURL.path == "/tmp/cmdrack-surface/Library/Caches/CmdRack/catalog.db")
        #expect(isolated.downloadsDirURL.path == "/tmp/cmdrack-surface/Library/Caches/CmdRack/downloads")
        #expect(isolated.mcpLogFileURL.path == "/tmp/cmdrack-surface/Library/Logs/CmdRack/mcp.jsonl")
        #expect(isolated.vfoxLegacyPluginsDirURL.path == "/tmp/cmdrack-surface/.version-fox/plugin")
        #expect(
            isolated.claudeDesktopConfigURL.path
                == "/tmp/cmdrack-surface/Library/Application Support/Claude/claude_desktop_config.json"
        )
        #expect(
            isolated.ptySessionsDirURL.path
                == "/tmp/cmdrack-surface/Library/Application Support/CmdRack/pty-sessions"
        )
        #expect(isolated.varHomebrewDirURL.path == "/tmp/cmdrack-surface/iso-brew/var/homebrew")
        #expect(isolated.varHomebrewPinnedDirURL.path == "/tmp/cmdrack-surface/iso-brew/var/homebrew/pinned")
        #expect(
            isolated.varHomebrewPinnedCasksDirURL.path
                == "/tmp/cmdrack-surface/iso-brew/var/homebrew/pinned_casks"
        )
        #expect(isolated.authoritativeBrewUserConfigDirURL.path == "/tmp/cmdrack-surface/.homebrew")
        #expect(isolated.brewTrustJSONURL.path == "/tmp/cmdrack-surface/.homebrew/trust.json")
        #expect(isolated.brewServicesEnvDirURL.path == "/tmp/cmdrack-surface/.homebrew/services")
        #expect(
            isolated.brewInternalAPIDirURL.path
                == "/tmp/cmdrack-surface/Library/Caches/Homebrew/api/internal"
        )
        #expect(AppPaths.expandTilde("~", homeDirectoryURL: root).path == "/tmp/cmdrack-surface")
        #expect(AppPaths.expandTilde("/var/tmp/x", homeDirectoryURL: root).path == "/var/tmp/x")
    }

    @Test("DomainModels DTOs, error payloads, and tiny budget fallbacks round-trip cleanly")
    func domainModelsRoundTrip() throws {
        let encoder = ActionPlan.makeJSONEncoder()
        let decoder = ActionPlan.makeJSONDecoder()
        let fixedDate = Date(timeIntervalSince1970: 1_797_000_000)

        let operation = PlanOperation(engine: .brew, action: .install, target: "jq")
        #expect(operation.hasValidTarget == true)

        let errorPayload = CLIErrorPayload(error: .brewNotInstalled)
        #expect(errorPayload.code == "brew_not_installed")
        #expect(errorPayload.recovery?.isEmpty == false)
        let errorEnvelope = CLIResponseEnvelope<String>(ok: false, error: errorPayload)
        let decodedErrEnvelope = try decoder.decode(
            CLIResponseEnvelope<String>.self,
            from: try encoder.encode(errorEnvelope)
        )
        #expect(decodedErrEnvelope == errorEnvelope)

        // Tiny budget forces empty list truncation fallback cleanly when empty envelope still fits.
        let tinyBudgetData = try ResponseBudgetEnforcer.encodeListWithinBudget(
            items: [String(repeating: "x", count: 400)],
            maxBytes: 256
        ) { $0 }
        let tinyEnvelope = try decoder.decode(CLIResponseEnvelope<[String]>.self, from: tinyBudgetData)
        #expect(tinyEnvelope.truncated == true)
        #expect(tinyEnvelope.data == [])

        // Impossible budget (smaller than empty envelope) must throw rather than violate <= maxBytes.
        #expect(throws: RackError.self) {
            _ = try ResponseBudgetEnforcer.encodeListWithinBudget(
                items: ["a"],
                maxBytes: 16
            ) { $0 }
        }

        let proxy = ProxyConfig(
            mode: .manual,
            httpProxy: "http://127.0.0.1:7890",
            httpsProxy: "http://127.0.0.1:7890",
            allProxy: nil,
            noProxy: "localhost"
        )
        #expect(try decoder.decode(ProxyConfig.self, from: try encoder.encode(proxy)) == proxy)

        let alias = LaunchAlias(
            alias: "ce",
            targetPath: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            caskToken: "coteditor",
            origin: .autoCask,
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        #expect(try decoder.decode(LaunchAlias.self, from: try encoder.encode(alias)) == alias)

        let appRecord = InstalledAppRecord(
            name: "CotEditor",
            path: "/Applications/CotEditor.app",
            bundleID: "com.coteditor.CotEditor",
            version: "5.0"
        )
        #expect(appRecord.id == appRecord.path)
        #expect(try decoder.decode(InstalledAppRecord.self, from: try encoder.encode(appRecord)) == appRecord)

        let shellEntry = ShellEntry(kind: .env, name: "APP_ENV", value: "dev", presetID: nil, sortOrder: 1)
        #expect(try decoder.decode(ShellEntry.self, from: try encoder.encode(shellEntry)) == shellEntry)

        let recentProject = RecentProjectRecord(path: "/tmp/demo", lastOpenedAt: fixedDate)
        #expect(try decoder.decode(RecentProjectRecord.self, from: try encoder.encode(recentProject)) == recentProject)

        let catalogRecord = BrewCatalogRecord(
            kind: .formula,
            token: "jq",
            desc: "Lightweight JSON processor",
            version: "1.7.1"
        )
        #expect(catalogRecord.id == "formula:homebrew/core/jq")
        let searchResult = BrewSearchResult(record: catalogRecord, installedVersion: "1.7.1", outdated: false)
        #expect(searchResult.id == "formula:homebrew/core/jq")
        #expect(searchResult.isInstalled == true)
        #expect(try decoder.decode(BrewSearchResult.self, from: try encoder.encode(searchResult)) == searchResult)

        let inventory = InstalledInventoryRecord(
            kind: .cask,
            token: "coteditor",
            tap: "homebrew/cask",
            installedVersion: "5.0",
            appPaths: ["/Applications/CotEditor.app"],
            updatedAt: fixedDate
        )
        #expect(inventory.id == "cask:homebrew/cask/coteditor")
        #expect(try decoder.decode(InstalledInventoryRecord.self, from: try encoder.encode(inventory)) == inventory)

        let plugin = VfoxPluginRecord(
            name: "nodejs",
            description: "Node.js runtime",
            homepage: "https://nodejs.org",
            manifestURL: "https://example.com/nodejs.json",
            registryURL: "https://example.com/index.json",
            updatedAt: fixedDate
        )
        #expect(plugin.id == "nodejs")
        #expect(try decoder.decode(VfoxPluginRecord.self, from: try encoder.encode(plugin)) == plugin)

        let diagnostic = DiagnosticSnapshot(
            source: .brewVulns,
            payloadJSON: "{\"ok\":true}",
            ok: true,
            updatedAt: fixedDate
        )
        #expect(try decoder.decode(DiagnosticSnapshot.self, from: try encoder.encode(diagnostic)) == diagnostic)

        let syncState = SyncStateRecord(
            source: .brewFormula,
            endpointURL: "https://formulae.brew.sh/api/formula.json",
            etag: "\"v1\"",
            lastOKAt: fixedDate,
            durationMS: 120,
            recordCount: 100
        )
        #expect(try decoder.decode(SyncStateRecord.self, from: try encoder.encode(syncState)) == syncState)

        let mcpLog = MCPLogEntry(
            timestamp: fixedDate,
            correlationID: UUID(),
            tool: "rack_inspect_env",
            ok: true,
            durationMS: 15,
            summary: "ok"
        )
        let mcpLogData = try encoder.encode(mcpLog)
        let mcpLogJSON = String(decoding: mcpLogData, as: UTF8.self)
        #expect(mcpLogJSON.contains("\"correlation_id\""))
        #expect(mcpLogJSON.contains("\"duration_ms\""))
        #expect(try decoder.decode(MCPLogEntry.self, from: mcpLogData) == mcpLog)

        let caskEvent = CaskInventoryChanged(installedTokens: ["coteditor"], timestamp: fixedDate)
        #expect(try decoder.decode(CaskInventoryChanged.self, from: try encoder.encode(caskEvent)) == caskEvent)

        let taskSnapshot = ActiveTaskSnapshot(
            engine: .brew,
            title: "Install jq",
            target: "jq",
            requiresElevation: false,
            startedAt: fixedDate
        )
        #expect(try decoder.decode(ActiveTaskSnapshot.self, from: try encoder.encode(taskSnapshot)) == taskSnapshot)

        let addition = VfoxAdditionDTO(name: "npm", version: "10.9.2")
        #expect(addition.name == "npm")
    }
}

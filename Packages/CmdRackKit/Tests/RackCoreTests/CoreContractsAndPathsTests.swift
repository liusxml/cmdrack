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
                PlanOperation(engine: .brew, action: .install, target: "jq"),
            ]
        )

        #expect(plan.schemaVersion == 1)
        #expect(plan.deepLinkString == "cmdrack://review-plan/\(planID.uuidString.lowercased())")
        #expect(plan.isExpired(at: now.addingTimeInterval(1799)) == false)
        #expect(plan.isExpired(at: now.addingTimeInterval(1801)) == true)

        let data = try ActionPlan.makeJSONEncoder().encode(plan)
        let decoded = try ActionPlan.makeJSONDecoder().decode(ActionPlan.self, from: data)
        #expect(decoded == plan)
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

        // brew.env follows XDG_CONFIG_HOME when HOMEBREW_USER_CONFIG_HOME is unset.
        #expect(paths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/custom-xdg/homebrew/brew.env")

        // HOMEBREW_USER_CONFIG_HOME overrides XDG_CONFIG_HOME.
        let userConfigPaths = AppPaths.isolated(
            root: root,
            environment: [
                "HOMEBREW_USER_CONFIG_HOME": "~/hb-user-cfg",
                "XDG_CONFIG_HOME": "~/custom-xdg",
            ]
        )
        #expect(userConfigPaths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/hb-user-cfg/brew.env")

        // Default brew.env when neither env var is set.
        let defaultPaths = AppPaths.isolated(root: root)
        #expect(defaultPaths.authoritativeBrewEnvURL.path == "/tmp/cmdrack-test-home/.homebrew/brew.env")
        #expect(defaultPaths.vfoxPluginsDirURL.path == "/tmp/cmdrack-test-home/.vfox/plugin")
        #expect(defaultPaths.targetZshrcURL.path == "/tmp/cmdrack-test-home/.zshrc")

        // ZDOTDIR and HOMEBREW_CASK_OPTS --appdir.
        #expect(paths.targetZshrcURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zshrc")
        #expect(paths.targetZprofileURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zprofile")
        #expect(paths.targetZshenvURL.path == "/tmp/cmdrack-test-home/custom-zsh/.zshenv")
        #expect(paths.homebrewCaskAppDirURL.path == "/tmp/cmdrack-test-home/My Apps")

        // Space-separated --appdir form.
        let spaceOptPaths = AppPaths.isolated(root: root, environment: ["HOMEBREW_CASK_OPTS": "--appdir /CustomApps"])
        #expect(spaceOptPaths.homebrewCaskAppDirURL.path == "/CustomApps")
    }

    @Test("resolveHostAppBundleURL and isSupportedAppInstallLocation validate /Applications and ~/Applications")
    func hostAppBundleValidation() {
        let root = URL(fileURLWithPath: "/tmp/cmdrack-home", isDirectory: true)
        let paths = AppPaths.isolated(root: root)

        let embeddedCLI = URL(fileURLWithPath: "/Applications/CmdRack.app/Contents/MacOS/cmdrack")
        let resolvedBundle = AppPaths.resolveHostAppBundleURL(from: embeddedCLI)
        #expect(resolvedBundle?.path == "/Applications/CmdRack.app")
        #expect(resolvedBundle.map { paths.isSupportedAppInstallLocation($0) } == true)

        let userBundle = URL(fileURLWithPath: "/tmp/cmdrack-home/Applications/CmdRack.app")
        #expect(paths.isSupportedAppInstallLocation(userBundle) == true)

        let dmgBundle = URL(fileURLWithPath: "/Volumes/CmdRack/CmdRack.app")
        #expect(paths.isSupportedAppInstallLocation(dmgBundle) == false)

        let translocationBundle = URL(
            fileURLWithPath: "/private/var/folders/xx/AppTranslocation/UUID/d/CmdRack.app"
        )
        #expect(paths.isSupportedAppInstallLocation(translocationBundle) == false)

        let randomCLI = URL(fileURLWithPath: "/opt/homebrew/bin/cmdrack")
        #expect(AppPaths.resolveHostAppBundleURL(from: randomCLI) == nil)
    }
}

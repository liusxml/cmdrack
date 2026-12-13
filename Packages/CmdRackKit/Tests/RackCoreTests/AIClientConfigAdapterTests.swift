import Foundation
import Testing

@testable import RackCore

@Suite("AIClientConfigAdapter")
struct AIClientConfigAdapterTests {
    private func makeIsolatedWorkspace(prefix: String) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-ai-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    @discardableResult
    private func createFakeCmdRackBundle(
        in applicationsDir: URL,
        bundleName: String = "CmdRack.app",
        createExecutable: Bool = true,
        permissions: UInt16 = 0o755
    ) throws -> (bundleURL: URL, cliURL: URL) {
        let bundleURL = applicationsDir.appendingPathComponent(bundleName, isDirectory: true)
        let helpersDir =
            bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpersDir, withIntermediateDirectories: true)
        let cliURL = helpersDir.appendingPathComponent("cmdrack", isDirectory: false)
        if createExecutable {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cliURL)
            try UnsafeDarwinBridge.setPermissionsOrThrow(permissions, atPath: cliURL.path)
        }
        return (bundleURL, cliURL)
    }

    // MARK: - 1. Host App Bundle Location Validation

    @Test("Validates /Applications and ~/Applications bundles and rejects DMG / App Translocation paths")
    func hostAppBundleValidation() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "bundle-valid")
        defer { try? FileManager.default.removeItem(at: root) }

        let adapter = AIClientConfigAdapter(paths: paths)

        // Direct .app path in /Applications.
        let systemBundle = URL(fileURLWithPath: "/Applications/CmdRack.app")
        #expect(try adapter.validateHostAppBundleURL(from: systemBundle).path == "/Applications/CmdRack.app")

        // Embedded CLI executable inside ~/Applications/CmdRack.app.
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (userBundle, userCLI) = try createFakeCmdRackBundle(in: userApps)
        let derived = try adapter.validateHostAppBundleURL(from: userCLI)
        #expect(derived.path == userBundle.resolvingSymlinksInPath().standardizedFileURL.path)
        #expect(
            AIClientConfigAdapter.embeddedCLIURL(forAppBundleURL: derived).path == derived.path
                + "/Contents/Helpers/cmdrack")

        // GUI executable inside Contents/MacOS/CmdRack also resolves to the enclosing bundle.
        let guiExecutable = URL(fileURLWithPath: "/Applications/CmdRack.app/Contents/MacOS/CmdRack")
        #expect(try adapter.validateHostAppBundleURL(from: guiExecutable).path == "/Applications/CmdRack.app")

        // Reject DMG /Volumes/ mount.
        let dmgBundle = URL(fileURLWithPath: "/Volumes/CmdRack/CmdRack.app")
        do {
            _ = try adapter.validateHostAppBundleURL(from: dmgBundle)
            Issue.record("Expected invalidAppInstallLocation for DMG bundle.")
        } catch .invalidAppInstallLocation {
            // Expected.
        }

        // Reject App Translocation path.
        let translocatedCLI = URL(
            fileURLWithPath: "/private/var/folders/xx/AppTranslocation/UUID/d/CmdRack.app/Contents/Helpers/cmdrack"
        )
        do {
            _ = try adapter.validateHostAppBundleURL(from: translocatedCLI)
            Issue.record("Expected invalidAppInstallLocation for App Translocation path.")
        } catch .invalidAppInstallLocation {
            // Expected.
        }

        // Reject arbitrary non-bundle binary path.
        do {
            _ = try adapter.validateHostAppBundleURL(from: URL(fileURLWithPath: "/opt/homebrew/bin/cmdrack"))
            Issue.record("Expected invalidAppInstallLocation for standalone CLI path.")
        } catch .invalidAppInstallLocation {
            // Expected.
        }
    }

    // MARK: - 2. Coding Agent SKILL.md & Copyable Client Snippets

    @Test("Exports concise ~30-line SKILL.md and generates copyable snippets for all 5 AI clients")
    func skillMarkdownAndClientSnippets() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "snippets")
        defer { try? FileManager.default.removeItem(at: root) }

        let adapter = AIClientConfigAdapter(paths: paths)
        let skill = adapter.exportSkillMarkdown()
        let lines = skill.components(separatedBy: "\n").filter { !$0.isEmpty || skill.contains("\n\n") }
        #expect(lines.count >= 20 && lines.count <= 38)
        #expect(skill.contains("name: cmdrack"))
        #expect(skill.contains("cmdrack status --json"))
        #expect(skill.contains("cmdrack search <query> --json"))
        #expect(skill.contains("cmdrack plan --action"))
        #expect(skill.contains("cmdrack://review-plan/<plan_id>"))
        let forbiddenHostHomePrefix = ["", "Users", ""].joined(separator: "/")
        #expect(!skill.contains(forbiddenHostHomePrefix))

        let customSkill = adapter.exportSkillMarkdown(cliCommand: "   ")
        #expect(customSkill == skill)

        let bundleURL = URL(fileURLWithPath: "/Applications/CmdRack.app")
        let allSnippets = try adapter.generateAllClientSnippets(appBundleURL: bundleURL)
        #expect(allSnippets.count == AIClientKind.allCases.count)

        let claudeDesktop = try adapter.generateClientSnippet(for: .claudeDesktop, appBundleURL: bundleURL)
        #expect(claudeDesktop.supportsAutomaticMerge == true)
        #expect(claudeDesktop.format == .json)
        #expect(claudeDesktop.snippet.contains("/Applications/CmdRack.app/Contents/Helpers/cmdrack"))
        #expect(!claudeDesktop.snippet.contains(#"\/Applications"#))

        let cursor = try adapter.generateClientSnippet(for: .cursor, appBundleURL: bundleURL)
        #expect(cursor.supportsAutomaticMerge == false)
        #expect(cursor.format == .json)

        let claudeCode = try adapter.generateClientSnippet(for: .claudeCode, appBundleURL: bundleURL)
        #expect(claudeCode.format == .shellCommand)
        #expect(claudeCode.cliCommand?.contains("claude mcp add --transport stdio cmdrack") == true)

        let codex = try adapter.generateClientSnippet(for: .codex, appBundleURL: bundleURL)
        #expect(codex.format == .toml)
        #expect(codex.snippet.contains("[mcp_servers.cmdrack]"))

        let windsurf = try adapter.generateClientSnippet(for: .windsurf, appBundleURL: bundleURL)
        #expect(windsurf.format == .json)

        // Verify all client display names are non-empty and distinct.
        let displayNames = AIClientKind.allCases.map(\.displayName)
        #expect(Set(displayNames).count == AIClientKind.allCases.count)
        #expect(displayNames.contains("Claude Desktop"))
        #expect(displayNames.contains("Cursor"))
        #expect(displayNames.contains("Claude Code"))
        #expect(displayNames.contains("Codex CLI"))
        #expect(displayNames.contains("Windsurf"))
    }

    // MARK: - 3. Claude Desktop Lossless Standard-JSON Merge, Backup & JSONC Degradation

    @Test("Merges and removes mcpServers.cmdrack losslessly with backup, diff preview, and 0o600 permissions")
    func claudeDesktopLosslessMergeAndRemoval() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "claude-merge")
        defer { try? FileManager.default.removeItem(at: root) }

        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, cliURL) = try createFakeCmdRackBundle(in: userApps)
        let expectedCLIPath = cliURL.resolvingSymlinksInPath().standardizedFileURL.path
        let t1 = Date(timeIntervalSince1970: 1_797_200_000)

        // 1. Fresh registration when config file does not exist yet.
        let previewNew = try adapter.previewClaudeDesktopRegistration(appBundleURL: bundleURL)
        guard case let .ready(changeNew) = previewNew else {
            Issue.record("Expected .ready preview for missing config.")
            return
        }
        #expect(changeNew.hasChanges == true)
        #expect(changeNew.unifiedDiff.contains("\"cmdrack\""))

        let applyNew = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: t1)
        guard case let .applied(configURL, backupNew, _, changedNew) = applyNew else {
            Issue.record("Expected .applied result.")
            return
        }
        #expect(changedNew == true)
        #expect(backupNew == nil)
        #expect(UnsafeDarwinBridge.inspectPath(configURL.path).permissions == 0o600)

        // 2. Seed existing config containing extra top-level keys, URLs with `https://`, and another MCP server.
        let existingJSON = """
            {
              "globalShortcut": "Option+Space",
              "homepage": "https://example.com/docs",
              "mcpServers": {
                "filesystem": {
                  "args": ["/tmp"],
                  "command": "/usr/local/bin/fs-server"
                }
              }
            }
            """
        try existingJSON.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        let mergeResult = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: t1.addingTimeInterval(30))
        guard case let .applied(_, backupMerge, mergeDiff, changedMerge) = mergeResult else {
            Issue.record("Expected .applied merge result.")
            return
        }
        #expect(changedMerge == true)
        let backupMergeURL = try #require(backupMerge)
        #expect(FileManager.default.fileExists(atPath: backupMergeURL.path))
        #expect(UnsafeDarwinBridge.inspectPath(backupMergeURL.path).permissions == 0o600)
        #expect(mergeDiff.contains("+\"cmdrack\"") || mergeDiff.contains("cmdrack"))

        let mergedData = try Data(contentsOf: paths.claudeDesktopConfigURL)
        let mergedObj = try #require(JSONSerialization.jsonObject(with: mergedData) as? [String: Any])
        #expect(mergedObj["globalShortcut"] as? String == "Option+Space")
        #expect(mergedObj["homepage"] as? String == "https://example.com/docs")
        let mergedServers = try #require(mergedObj["mcpServers"] as? [String: Any])
        #expect(mergedServers["filesystem"] != nil)
        let cmdrackNode = try #require(mergedServers["cmdrack"] as? [String: Any])
        #expect(cmdrackNode["command"] as? String == expectedCLIPath)
        #expect(cmdrackNode["args"] as? [String] == ["mcp-server"])

        // 3. Re-registering same config is a clean idempotent no-op.
        let idempotent = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: t1.addingTimeInterval(60))
        guard case let .applied(_, idempotentBackup, _, idempotentChanged) = idempotent else {
            Issue.record("Expected idempotent .applied result.")
            return
        }
        #expect(idempotentChanged == false)
        #expect(idempotentBackup == nil)

        // 4. Unregister removes ONLY `cmdrack` while preserving `filesystem` and `globalShortcut`.
        let removePreview = try adapter.previewClaudeDesktopRemoval()
        guard case let .ready(removeChange) = removePreview else {
            Issue.record("Expected .ready removal preview.")
            return
        }
        #expect(removeChange.hasChanges == true)

        let removeResult = try adapter.unregisterClaudeDesktop(now: t1.addingTimeInterval(90))
        guard case let .applied(_, backupRemove, _, changedRemove) = removeResult else {
            Issue.record("Expected .applied unregister result.")
            return
        }
        #expect(changedRemove == true)
        #expect(backupRemove != nil)

        let afterRemoveData = try Data(contentsOf: paths.claudeDesktopConfigURL)
        let afterRemoveObj = try #require(JSONSerialization.jsonObject(with: afterRemoveData) as? [String: Any])
        #expect(afterRemoveObj["globalShortcut"] as? String == "Option+Space")
        let afterRemoveServers = try #require(afterRemoveObj["mcpServers"] as? [String: Any])
        #expect(afterRemoveServers["filesystem"] != nil)
        #expect(afterRemoveServers["cmdrack"] == nil)

        // 5. Unregistering when already absent is a no-op.
        let removeAgain = try adapter.unregisterClaudeDesktop(now: t1.addingTimeInterval(120))
        guard case let .applied(_, _, _, changedAgain) = removeAgain else {
            Issue.record("Expected .applied no-op result.")
            return
        }
        #expect(changedAgain == false)
    }

    @Test(
        "Degrades cleanly without corrupting disk on JSONC comments, malformed JSON, non-object root, or bad mcpServers"
    )
    func claudeDesktopDegradationCases() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "claude-degrade")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)

        // String-embedded `//`, `/*`, and escaped quotes `\"` must NOT trigger false positives.
        #expect(AIClientConfigAdapter.containsJSONCComments(#"{"url":"https://a.b","note":"/* ok */"}"#) == false)
        #expect(AIClientConfigAdapter.containsJSONCComments(#"{"escaped":"quote \" // still string"}"#) == false)
        #expect(AIClientConfigAdapter.containsJSONCComments("{\n  // comment\n  \"a\": 1\n}") == true)
        #expect(AIClientConfigAdapter.containsJSONCComments("{\n  /* block */ \"a\": 1\n}") == true)

        let cases: [(content: String, expected: ClaudeDesktopDegradationReason)] = [
            ("{\n  // user comment\n  \"mcpServers\": {}\n}\n", .jsoncCommentsDetected),
            ("{\n  /* block comment */\n  \"mcpServers\": {}\n}\n", .jsoncCommentsDetected),
            ("{ not valid json at all", .malformedJSON),
            ("[1, 2, 3]", .nonObjectRoot),
            (#"{"mcpServers": "not-a-dict"}"#, .invalidMCPServersNode),
        ]

        for (content, expectedReason) in cases {
            try content.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)
            let result = try adapter.registerClaudeDesktop(appBundleURL: bundleURL)
            guard case let .degradedToSnippet(reason, snippet, configURL) = result else {
                Issue.record("Expected degradation \(expectedReason) for content: \(content)")
                continue
            }
            #expect(reason == expectedReason)
            #expect(snippet.client == .claudeDesktop)
            #expect(configURL == paths.claudeDesktopConfigURL)
            // Original file must remain byte-for-byte intact!
            let preserved = try String(contentsOf: paths.claudeDesktopConfigURL, encoding: .utf8)
            #expect(preserved == content)
        }
    }

    @Test("Enforces symlink guard on claude_desktop_config.json")
    func claudeDesktopSymlinkGuard() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "claude-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let realFile = root.appendingPathComponent("real_claude.json")
        try "{}".write(to: realFile, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: paths.claudeDesktopConfigURL, withDestinationURL: realFile)

        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)

        do {
            _ = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, allowSymlinkTargetWrite: false)
            Issue.record("Expected configSymlinkDetected on symlinked claude_desktop_config.json.")
        } catch .configSymlinkDetected {
            // Expected.
        }

        let allowed = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, allowSymlinkTargetWrite: true)
        guard case let .applied(_, _, _, changed) = allowed else {
            Issue.record("Expected .applied when allowSymlinkTargetWrite is true.")
            return
        }
        #expect(changed == true)
        #expect(UnsafeDarwinBridge.inspectPath(paths.claudeDesktopConfigURL.path).isSymlink == true)
        #expect(try String(contentsOf: realFile, encoding: .utf8).contains("mcp-server"))
    }

    // MARK: - 4. External Config Audit & `brew mcp-server` Overlap Detection

    @Test(
        "Audits registered configs for healthy, stale, missing, unsupported, unparseable, and brew mcp-server overlap")
    func auditRegisteredConfigsAndBrewOverlap() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "audit")
        defer { try? FileManager.default.removeItem(at: root) }

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (userBundle, userCLI) = try createFakeCmdRackBundle(in: userApps)

        let badApps = root.appendingPathComponent("Volumes/CmdRack", isDirectory: true)
        let (_, dmgCLI) = try createFakeCmdRackBundle(in: badApps)

        // 1. Claude Desktop: healthy + brew mcp-server overlap!
        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let claudeJSON = """
            {
              "mcpServers": {
                "cmdrack": { "command": "\(userCLI.path)", "args": ["mcp-server"] },
                "homebrew": { "command": "/opt/homebrew/bin/brew", "args": ["mcp-server"] }
              }
            }
            """
        try claudeJSON.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        // 2. Cursor: JSONC comment -> unparseableConfig.
        let cursorURL = paths.homeDirectoryURL.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(
            at: cursorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{ // comment\n \"mcpServers\": {} }\n".write(to: cursorURL, atomically: true, encoding: .utf8)

        // 3. Claude Code: missing binary path.
        let claudeCodeURL = paths.homeDirectoryURL.appendingPathComponent(".claude.json")
        try
            #"{"mcpServers":{"cmdrack":{"command":"/Applications/Gone.app/Contents/Helpers/cmdrack","args":["mcp-server"]}}}"#
            .write(to: claudeCodeURL, atomically: true, encoding: .utf8)

        // 4. Windsurf: unsupported install location (DMG binary that exists on disk).
        let windsurfURL = paths.homeDirectoryURL.appendingPathComponent(".codeium/windsurf/mcp_config.json")
        try FileManager.default.createDirectory(
            at: windsurfURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {"mcpServers":{"cmdrack":{"command":"\(dmgCLI.path)","args":["mcp-server"]}}}
        """.write(to: windsurfURL, atomically: true, encoding: .utf8)

        // 5. Codex TOML: stale bundle path + brew mcp-server overlap!
        let codexURL = paths.homeDirectoryURL.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(
            at: codexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        [mcp_servers.cmdrack]
        command = "\(userCLI.path)"
        args = ["mcp-server"]

        [mcp_servers.brew]
        command = "brew"
        args = ["mcp-server"]
        """.write(to: codexURL, atomically: true, encoding: .utf8)

        // Extra targets: notConfigured JSON, malformed JSON, unreadable path, standalone non-.app binary, TOML without cmdrack.
        let extraURL = root.appendingPathComponent("extra_mcp.json")
        try #"{"mcpServers":{"other":{"command":"/usr/bin/true","args":[]}}}"#
            .write(to: extraURL, atomically: true, encoding: .utf8)

        let malformedURL = root.appendingPathComponent("malformed.json")
        try "{not-valid-json".write(to: malformedURL, atomically: true, encoding: .utf8)

        let unreadableDirURL = root.appendingPathComponent("unreadable_config_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableDirURL, withIntermediateDirectories: true)

        let nonBundleBinaryURL = root.appendingPathComponent("standalone_cmd.json")
        try #"{"mcpServers":{"cmdrack":{"command":"/usr/bin/true","args":["mcp-server"]}}}"#
            .write(to: nonBundleBinaryURL, atomically: true, encoding: .utf8)

        let emptyTomlURL = root.appendingPathComponent("other.toml")
        try """
        # comment only
        [mcp_servers.other]
        command = "/usr/bin/true"
        args = []
        """.write(to: emptyTomlURL, atomically: true, encoding: .utf8)

        let adapter = AIClientConfigAdapter(paths: paths)
        let report = adapter.auditRegisteredConfigurations(
            expectedAppBundleURL: userBundle,
            additionalTargets: [
                (.cursor, extraURL),
                (.cursor, malformedURL),
                (.cursor, unreadableDirURL),
                (.windsurf, nonBundleBinaryURL),
                (.codex, emptyTomlURL),
            ]
        )

        #expect(report.hasBrewMCPOverlapRisk == true)
        #expect(report.brewMCPOverlaps.count == 2)
        #expect(Set(report.brewMCPOverlaps.map(\.client)) == [.claudeDesktop, .codex])

        let byClient = Dictionary(grouping: report.entries, by: \.client)
        #expect(byClient[.claudeDesktop]?.first?.health == .healthy)
        #expect(byClient[.claudeCode]?.first?.health == .missingBinary)
        #expect(byClient[.windsurf]?.count == 2)
        #expect(byClient[.windsurf]?.allSatisfy { $0.health == .unsupportedInstallLocation } == true)
        #expect(byClient[.codex]?.contains { $0.health == .healthy } == true)
        #expect(byClient[.codex]?.contains { $0.health == .notConfigured } == true)
        #expect(byClient[.cursor]?.filter { $0.health == .unparseableConfig }.count == 3)
        #expect(byClient[.cursor]?.contains { $0.health == .notConfigured } == true)

        // When expectedAppBundleURL differs from registered bundle, reports `.staleBundlePath`.
        let staleReport = adapter.auditRegisteredConfigurations(
            expectedAppBundleURL: URL(fileURLWithPath: "/Applications/CmdRack.app")
        )
        let claudeEntry = try #require(staleReport.entries.first { $0.client == .claudeDesktop })
        #expect(claudeEntry.health == .staleBundlePath)
    }

    // MARK: - 5. Safe `cmdrack` CLI Symlink Manager

    @Test("Installs, inspects, updates, and removes cmdrack CLI symlink at Homebrew prefix")
    func cliSymlinkPrimaryLifecycle() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "cli-primary")
        defer { try? FileManager.default.removeItem(at: root) }

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (userBundle, userCLI) = try createFakeCmdRackBundle(in: userApps)
        let adapter = AIClientConfigAdapter(paths: paths)

        // Initially not present.
        let initialStatus = adapter.cliSymlinkStatus(expectedAppBundleURL: userBundle)
        #expect(initialStatus.primaryState == .notPresent)
        #expect(initialStatus.fallbackState == .notPresent)
        #expect(initialStatus.activeManagedSymlinkURL == nil)

        // Install at primary `<prefix>/bin/cmdrack`.
        let installed = try adapter.installCLISymlink(appBundleURL: userBundle)
        #expect(installed.usedFallbackLocation == false)
        #expect(installed.symlinkURL == adapter.primaryCLISymlinkURL)
        #expect(installed.targetURL.path == userCLI.resolvingSymlinksInPath().standardizedFileURL.path)

        let afterInstall = adapter.cliSymlinkStatus(expectedAppBundleURL: userBundle)
        #expect(afterInstall.activeManagedSymlinkURL == adapter.primaryCLISymlinkURL)
        guard case let .managedSymlink(targetPath, isExecutable, matchesExpected) = afterInstall.primaryState else {
            Issue.record("Expected managedSymlink at primary location.")
            return
        }
        #expect(targetPath == installed.targetURL.path)
        #expect(isExecutable == true)
        #expect(matchesExpected == true)

        // Re-installing updates existing managed symlink cleanly to a second real executable bundle.
        let (userBundleV2, userCLIV2) = try createFakeCmdRackBundle(in: userApps, bundleName: "CmdRackV2.app")
        let expectedV2Path = userCLIV2.resolvingSymlinksInPath().standardizedFileURL.path
        let updated = try adapter.installCLISymlink(appBundleURL: userBundleV2)
        #expect(updated.usedFallbackLocation == false)
        #expect(updated.targetURL.path == expectedV2Path)
        #expect(
            try UnsafeDarwinBridge.readSymlinkDestination(atPath: adapter.primaryCLISymlinkURL.path) == expectedV2Path)
        #expect(
            adapter.cliSymlinkStatus(expectedAppBundleURL: userBundleV2).primaryState
                == .managedSymlink(targetPath: expectedV2Path, isTargetExecutable: true, matchesExpectedBundle: true)
        )

        // Remove cleanly.
        let removed = try adapter.removeCLISymlink()
        #expect(removed == [adapter.primaryCLISymlinkURL])
        #expect(adapter.cliSymlinkStatus().primaryState == .notPresent)
    }

    @Test("Falls back to ~/.local/bin/cmdrack when Homebrew prefix bin/ is not writable")
    func cliSymlinkFallbackWhenPrefixReadOnly() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "cli-fallback")
        let primaryBinDir = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true)
        defer {
            _ = UnsafeDarwinBridge.setPermissions(0o755, atPath: primaryBinDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        try FileManager.default.createDirectory(at: primaryBinDir, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o555, atPath: primaryBinDir.path)

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (userBundle, _) = try createFakeCmdRackBundle(in: userApps)
        let adapter = AIClientConfigAdapter(paths: paths)

        let result = try adapter.installCLISymlink(appBundleURL: userBundle)
        #expect(result.usedFallbackLocation == true)
        #expect(result.symlinkURL == adapter.fallbackCLISymlinkURL)
        #expect(
            adapter.cliSymlinkStatus(expectedAppBundleURL: userBundle).activeManagedSymlinkURL
                == adapter.fallbackCLISymlinkURL)

        let removed = try adapter.removeCLISymlink()
        #expect(removed == [adapter.fallbackCLISymlinkURL])
    }

    @Test("Never clobbers unrelated regular binaries or unrelated symlinks on install or remove")
    func cliSymlinkNeverClobbersUnrelatedBinary() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "cli-noclub")
        defer { try? FileManager.default.removeItem(at: root) }

        let primaryBinDir = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryBinDir, withIntermediateDirectories: true)
        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)

        // Case 1: Unrelated regular file at primary path.
        try Data("unrelated binary content".utf8).write(to: adapter.primaryCLISymlinkURL)
        #expect(adapter.cliSymlinkStatus().primaryState == .unrelatedFile)

        do {
            _ = try adapter.installCLISymlink(appBundleURL: bundleURL)
            Issue.record("Expected ioError refusing to clobber unrelated regular binary.")
        } catch .ioError {
            // Expected.
        }
        #expect(try String(contentsOf: adapter.primaryCLISymlinkURL, encoding: .utf8) == "unrelated binary content")

        // removeCLISymlink must leave unrelated regular file untouched.
        let removed1 = try adapter.removeCLISymlink()
        #expect(removed1.isEmpty)
        #expect(FileManager.default.fileExists(atPath: adapter.primaryCLISymlinkURL.path))

        // Case 2: Unrelated symlink pointing to non-CmdRack tool.
        try FileManager.default.removeItem(at: adapter.primaryCLISymlinkURL)
        try FileManager.default.createSymbolicLink(
            atPath: adapter.primaryCLISymlinkURL.path,
            withDestinationPath: "/usr/local/bin/some-other-tool"
        )
        #expect(
            adapter.cliSymlinkStatus().primaryState == .unrelatedSymlink(targetPath: "/usr/local/bin/some-other-tool"))

        do {
            _ = try adapter.installCLISymlink(appBundleURL: bundleURL)
            Issue.record("Expected ioError refusing to clobber unrelated symlink.")
        } catch .ioError {
            // Expected.
        }
        let removed2 = try adapter.removeCLISymlink()
        #expect(removed2.isEmpty)
        #expect(UnsafeDarwinBridge.inspectPath(adapter.primaryCLISymlinkURL.path).isSymlink == true)
    }

    @Test("Handles same-second backup collision, symlinked backups dir, fallback conflicts, and error classification")
    func backupCollisionsFallbackConflictsAndErrorHelpers() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "edge-cases")
        let primaryBinDir = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true)
        let fallbackBinDir = paths.homeDirectoryURL.appendingPathComponent(".local/bin", isDirectory: true)
        defer {
            _ = UnsafeDarwinBridge.setPermissions(0o755, atPath: primaryBinDir.path)
            _ = UnsafeDarwinBridge.setPermissions(0o755, atPath: fallbackBinDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)
        let sameTimestamp = Date(timeIntervalSince1970: 1_797_300_000)

        // 1. Two backups within the exact same second produce distinct backup files without overwriting.
        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try #"{"a":1}"#.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)
        let r1 = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: sameTimestamp)
        try #"{"a":2}"#.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)
        let r2 = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: sameTimestamp)
        if case let .applied(_, b1, _, _) = r1, case let .applied(_, b2, _, _) = r2 {
            #expect(b1 != nil && b2 != nil)
            #expect(b1 != b2)
        } else {
            Issue.record("Expected two .applied results with distinct backup URLs.")
        }

        // 2. Symlinked backups directory is rejected cleanly.
        try FileManager.default.removeItem(at: paths.backupsDirURL)
        let altBackups = root.appendingPathComponent("alt-backups", isDirectory: true)
        try FileManager.default.createDirectory(at: altBackups, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.backupsDirURL, withDestinationURL: altBackups)
        try #"{"a":3}"#.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)
        do {
            _ = try adapter.registerClaudeDesktop(appBundleURL: bundleURL, now: sameTimestamp)
            Issue.record("Expected configSymlinkDetected for symlinked backupsDirURL.")
        } catch .configSymlinkDetected {
            // Expected.
        }

        // 3. Fallback location unrelated conflict and both-unwritable error.
        try FileManager.default.createDirectory(at: primaryBinDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fallbackBinDir, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o555, atPath: primaryBinDir.path)

        try Data("unrelated".utf8).write(to: adapter.fallbackCLISymlinkURL)
        do {
            _ = try adapter.installCLISymlink(appBundleURL: bundleURL)
            Issue.record("Expected ioError for unrelated binary at fallback location.")
        } catch .ioError {
            // Expected.
        }
        try FileManager.default.removeItem(at: adapter.fallbackCLISymlinkURL)

        try UnsafeDarwinBridge.setPermissionsOrThrow(0o555, atPath: fallbackBinDir.path)
        do {
            _ = try adapter.installCLISymlink(appBundleURL: bundleURL)
            Issue.record("Expected ioError when both primary and fallback bin dirs are read-only.")
        } catch .ioError {
            // Expected.
        }

        // 4. Verify POSIX, Cocoa, wrapped underlying, and non-permission error classification.
        let posixErr = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.EACCES.rawValue))
        let wrappedErr = NSError(
            domain: "CustomDomain",
            code: 99,
            userInfo: [NSUnderlyingErrorKey: posixErr]
        )
        let otherErr = NSError(domain: "CustomDomain", code: 1)
        #expect(AIClientConfigAdapter.isPermissionDeniedError(posixErr) == true)
        #expect(AIClientConfigAdapter.isPermissionDeniedError(wrappedErr) == true)
        #expect(AIClientConfigAdapter.isPermissionDeniedError(otherErr) == false)
    }

    // MARK: - 6. Hardened Security, Concurrency, UTF-8, TOML & Relative Symlink Guarantees

    @Test(
        "Verifies executable helper before write operations while keeping previews, snippets, and removals independent")
    func verifiesExecutableHelperBeforeWritesOnly() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "exec-helper")
        defer { try? FileManager.default.removeItem(at: root) }

        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)

        let (missingHelperBundle, _) = try createFakeCmdRackBundle(
            in: userApps,
            bundleName: "CmdRackMissing.app",
            createExecutable: false
        )
        let (nonExecBundle, _) = try createFakeCmdRackBundle(
            in: userApps,
            bundleName: "CmdRackNonExec.app",
            createExecutable: true,
            permissions: 0o644
        )

        // Previews and snippets remain read-only and succeed even without a runnable helper binary.
        _ = try adapter.generateClientSnippet(for: .claudeDesktop, appBundleURL: missingHelperBundle)
        _ = try adapter.previewClaudeDesktopRegistration(appBundleURL: missingHelperBundle)

        // Writes MUST fail with `.ioError` for missing or non-executable helpers.
        for invalidBundle in [missingHelperBundle, nonExecBundle] {
            do {
                _ = try adapter.registerClaudeDesktop(appBundleURL: invalidBundle)
                Issue.record("Expected ioError for missing/non-executable helper in registerClaudeDesktop.")
            } catch .ioError {
                // Expected.
            }
            do {
                _ = try adapter.installCLISymlink(appBundleURL: invalidBundle)
                Issue.record("Expected ioError for missing/non-executable helper in installCLISymlink.")
            } catch .ioError {
                // Expected.
            }
        }

        // Unregistering and removing symlinks still work even if the previously linked binary is gone.
        let (realBundle, realCLI) = try createFakeCmdRackBundle(in: userApps, bundleName: "CmdRackReal.app")
        _ = try adapter.registerClaudeDesktop(appBundleURL: realBundle)
        _ = try adapter.installCLISymlink(appBundleURL: realBundle)
        try FileManager.default.removeItem(at: realCLI)

        let unregistered = try adapter.unregisterClaudeDesktop()
        guard case let .applied(_, _, _, changed) = unregistered else {
            Issue.record("Expected .applied when unregistering after helper deletion.")
            return
        }
        #expect(changed == true)
        let removedLinks = try adapter.removeCLISymlink()
        #expect(removedLinks == [adapter.primaryCLISymlinkURL])
    }

    @Test("Degrades Claude Desktop removal to removal guidance and rejects invalid UTF-8 cleanly")
    func removalDegradationGuidanceAndInvalidUTF8() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "removal-utf8")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)

        // 1. JSONC config: removal preview & unregister return removal guidance (never add-snippet!).
        let jsonc = "{\n  // comment\n  \"mcpServers\": { \"cmdrack\": {} }\n}\n"
        try jsonc.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        let removePreview = try adapter.previewClaudeDesktopRemoval()
        guard case let .degradedToSnippet(previewReason, previewGuidance, _) = removePreview else {
            Issue.record("Expected .degradedToSnippet on JSONC removal preview.")
            return
        }
        #expect(previewReason == .jsoncCommentsDetected)
        #expect(previewGuidance.supportsAutomaticMerge == false)
        #expect(previewGuidance.snippet.localizedCaseInsensitiveContains("remove"))
        #expect(!previewGuidance.snippet.contains("mcp-server"))

        let removeResult = try adapter.unregisterClaudeDesktop()
        guard case let .degradedToSnippet(applyReason, applyGuidance, _) = removeResult else {
            Issue.record("Expected .degradedToSnippet on JSONC unregister.")
            return
        }
        #expect(applyReason == .jsoncCommentsDetected)
        #expect(applyGuidance.supportsAutomaticMerge == false)
        #expect(applyGuidance.snippet.localizedCaseInsensitiveContains("remove"))
        #expect(try String(contentsOf: paths.claudeDesktopConfigURL, encoding: .utf8) == jsonc)

        // 2. Invalid UTF-8 bytes in Claude Desktop config degrade cleanly to .malformedJSON without mutating disk.
        let invalidUTF8 = Data([0xFF, 0xFE, 0x7B, 0x7D])
        try invalidUTF8.write(to: paths.claudeDesktopConfigURL)

        let registerInvalid = try adapter.registerClaudeDesktop(appBundleURL: bundleURL)
        guard case let .degradedToSnippet(regReason, _, _) = registerInvalid else {
            Issue.record("Expected .degradedToSnippet on invalid UTF-8 registration.")
            return
        }
        #expect(regReason == .malformedJSON)
        #expect(try Data(contentsOf: paths.claudeDesktopConfigURL) == invalidUTF8)

        // 3. Audit flags invalid UTF-8 in both JSON and TOML as .unparseableConfig.
        let invalidTOMLURL = paths.homeDirectoryURL.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(
            at: invalidTOMLURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try invalidUTF8.write(to: invalidTOMLURL)

        let auditReport = adapter.auditRegisteredConfigurations()
        let claudeAudit = try #require(auditReport.entries.first { $0.client == .claudeDesktop })
        let codexAudit = try #require(auditReport.entries.first { $0.client == .codex })
        #expect(claudeAudit.health == .unparseableConfig)
        #expect(codexAudit.health == .unparseableConfig)
    }

    @Test("Detects concurrent external edits to claude_desktop_config.json without clobbering them")
    func claudeDesktopConcurrentEditConflictDetection() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "claude-conflict")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try #"{"theme":"dark"}"#.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        let adapter = AIClientConfigAdapter(paths: paths)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)

        let externalEdit = #"{"theme":"light","userNote":"concurrent-edit"}"#
        do {
            _ = try adapter.registerClaudeDesktop(
                appBundleURL: bundleURL,
                onBeforeCommitForTesting: {
                    try? externalEdit.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)
                }
            )
            Issue.record("Expected ioError when claude_desktop_config.json changes concurrently before commit.")
        } catch .ioError {
            // Expected.
        }

        // External edit must remain intact on disk.
        #expect(try String(contentsOf: paths.claudeDesktopConfigURL, encoding: .utf8) == externalEdit)
    }

    @Test("Audits multiple brew overlaps in TOML, decodes TOML escapes/single-quotes, and rejects non-helper binaries")
    func tomlOverlapsEscapesAndNonHelperAudit() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "toml-audit")
        defer { try? FileManager.default.removeItem(at: root) }

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (quotedBundle, _) = try createFakeCmdRackBundle(in: userApps, bundleName: #"Rack"Lab.app"#)
        let (normalBundle, normalCLI) = try createFakeCmdRackBundle(in: userApps, bundleName: "CmdRack.app")

        // Create a real executable GUI binary under Contents/MacOS/CmdRack (NOT the cmdrack helper!).
        let macOSDir = normalBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let guiBinary = macOSDir.appendingPathComponent("CmdRack", isDirectory: false)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: guiBinary)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: guiBinary.path)

        let adapter = AIClientConfigAdapter(paths: paths)

        // 1. Round-trip bundle with embedded quote through Codex TOML snippet + audit + multiple brew overlaps!
        let codexSnippet = try adapter.generateClientSnippet(for: .codex, appBundleURL: quotedBundle)
        let codexConfigURL = paths.homeDirectoryURL.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(
            at: codexConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tomlWithTwoOverlaps = """
            \(codexSnippet.snippet)

            [mcp_servers.brew_z]
            command = '/opt/homebrew/bin/brew'
            args = ['mcp-server']

            [mcp_servers.brew_a]
            command = "brew"
            args = ["mcp-server"]
            """
        try tomlWithTwoOverlaps.write(to: codexConfigURL, atomically: true, encoding: .utf8)

        // 2. Single-quoted literal TOML command pointing to normal helper.
        let literalTomlURL = root.appendingPathComponent("literal.toml")
        try """
        [mcp_servers.cmdrack]
        command = '\(normalCLI.path)'
        args = ['mcp-server']
        """.write(to: literalTomlURL, atomically: true, encoding: .utf8)

        // 3. Claude Desktop pointing to GUI executable `Contents/MacOS/CmdRack` instead of `Contents/Helpers/cmdrack`.
        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"mcpServers":{"cmdrack":{"command":"\(guiBinary.path)","args":["mcp-server"]}}}
        """.write(to: paths.claudeDesktopConfigURL, atomically: true, encoding: .utf8)

        // Audit with `expectedAppBundleURL: nil` MUST still reject `Contents/MacOS/CmdRack`!
        let report = adapter.auditRegisteredConfigurations(
            expectedAppBundleURL: nil,
            additionalTargets: [(.codex, literalTomlURL)]
        )
        let codexEntries = report.entries.filter { $0.client == .codex }
        #expect(codexEntries.count == 2)
        #expect(codexEntries.allSatisfy { $0.health == .healthy })

        let claudeEntry = try #require(report.entries.first { $0.client == .claudeDesktop })
        #expect(claudeEntry.health == .unsupportedInstallLocation)

        #expect(report.brewMCPOverlaps.map(\.serverName) == ["brew_a", "brew_z"])

        // Direct unit tests for TOML string escape decoding edge cases.
        #expect(AIClientConfigAdapter.parseTOMLStringValue(#"'literal \n path'"#) == #"literal \n path"#)
        #expect(AIClientConfigAdapter.parseTOMLStringValue(#""a\"b\\c\n\r\t\b\f""#) == "a\"b\\c\n\r\t\u{08}\u{0C}")
        #expect(AIClientConfigAdapter.parseTOMLStringValue(#""\u0041\U00000042""#) == "AB")
        #expect(AIClientConfigAdapter.parseTOMLStringValue(#""bad\qescape""#) == nil)
        #expect(AIClientConfigAdapter.parseTOMLStringValue(#""unterminated"#) == nil)
        #expect(AIClientConfigAdapter.parseTOMLStringValue("'unterminated") == nil)
        #expect(AIClientConfigAdapter.parseTOMLStringValue("unquoted") == nil)
        #expect(AIClientConfigAdapter.parseTOMLStringValue("") == nil)
    }

    @Test("Resolves relative CLI symlink targets against the symlink parent directory and preserves raw target path")
    func relativeCLISymlinkResolution() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "rel-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (userBundle, _) = try createFakeCmdRackBundle(in: userApps)
        let adapter = AIClientConfigAdapter(paths: paths)

        // In AppPaths.isolated(root:), primaryCLISymlinkURL is `<root>/opt/homebrew/bin/cmdrack`,
        // while `userApps` is `<root>/Applications`. Relative from `<root>/opt/homebrew/bin`:
        let primaryBinDir = adapter.primaryCLISymlinkURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: primaryBinDir, withIntermediateDirectories: true)
        let relativeDestination = "../../../Applications/CmdRack.app/Contents/Helpers/cmdrack"
        try FileManager.default.createSymbolicLink(
            atPath: adapter.primaryCLISymlinkURL.path,
            withDestinationPath: relativeDestination
        )

        let status = adapter.cliSymlinkStatus(expectedAppBundleURL: userBundle)
        guard case let .managedSymlink(targetPath, isExecutable, matchesExpected) = status.primaryState else {
            Issue.record("Expected managedSymlink for relative symlink target.")
            return
        }
        #expect(targetPath == relativeDestination)
        #expect(isExecutable == true)
        #expect(matchesExpected == true)

        // Safe non-recursive removal succeeds on the relative managed symlink too.
        let removed = try adapter.removeCLISymlink()
        #expect(removed == [adapter.primaryCLISymlinkURL])
        #expect(adapter.cliSymlinkStatus().primaryState == .notPresent)
    }

    @Test("UnsafeDarwinBridge atomic unique file and identity-checked symlink primitives enforce race safety")
    func unsafeDarwinBridgeAtomicPrimitives() throws {
        let (root, _) = try makeIsolatedWorkspace(prefix: "darwin-primitives")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. createUniqueSecureFileAtomically avoids clobbering on EEXIST.
        let f1 = try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: root,
            preferredFilename: "backup.json",
            permissions: 0o600,
            contents: Data("first".utf8)
        )
        let f2 = try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: root,
            preferredFilename: "backup.json",
            permissions: 0o600,
            contents: Data("second".utf8)
        )
        #expect(f1 != f2)
        #expect(try String(contentsOf: f1, encoding: .utf8) == "first")
        #expect(try String(contentsOf: f2, encoding: .utf8) == "second")

        // 2. placeSymlinkAtomically returns .conflictExists on EEXIST when replacing is nil.
        let existingFile = root.appendingPathComponent("occupied")
        try Data("keep".utf8).write(to: existingFile)
        let conflictStatus = UnsafeDarwinBridge.placeSymlinkAtomically(
            atPath: existingFile.path,
            destinationPath: "/Applications/CmdRack.app/Contents/Helpers/cmdrack",
            replacing: nil
        )
        #expect(conflictStatus == .conflictExists)
        #expect(try String(contentsOf: existingFile, encoding: .utf8) == "keep")

        // 3. placeSymlinkAtomically & unlinkSymlinkIfMatching reject mismatched symlink identity.
        let linkURL = root.appendingPathComponent("managed-link")
        #expect(
            UnsafeDarwinBridge.placeSymlinkAtomically(
                atPath: linkURL.path,
                destinationPath: "/Applications/CmdRack.app/Contents/Helpers/cmdrack",
                replacing: nil
            ) == .installed
        )
        let stat = UnsafeDarwinBridge.inspectPath(linkURL.path)
        let wrongIdentity = UnsafeDarwinBridge.SymlinkIdentity(
            inode: (stat.inode ?? 0) &+ 999,
            deviceID: stat.deviceID,
            destination: "/Applications/CmdRack.app/Contents/Helpers/cmdrack"
        )
        #expect(
            UnsafeDarwinBridge.placeSymlinkAtomically(
                atPath: linkURL.path,
                destinationPath: "/Applications/Other.app/Contents/Helpers/cmdrack",
                replacing: wrongIdentity
            ) == .conflictExists
        )
        do {
            _ = try UnsafeDarwinBridge.unlinkSymlinkIfMatching(atPath: linkURL.path, expected: wrongIdentity)
            Issue.record("Expected ioError on symlink inode mismatch.")
        } catch .ioError {
            // Expected.
        }

        let wrongDestIdentity = UnsafeDarwinBridge.SymlinkIdentity(
            inode: try #require(stat.inode),
            deviceID: stat.deviceID,
            destination: "/Applications/Different.app/Contents/Helpers/cmdrack"
        )
        do {
            _ = try UnsafeDarwinBridge.unlinkSymlinkIfMatching(atPath: linkURL.path, expected: wrongDestIdentity)
            Issue.record("Expected ioError on symlink destination mismatch.")
        } catch .ioError {
            // Expected.
        }

        let rightIdentity = UnsafeDarwinBridge.SymlinkIdentity(
            inode: try #require(stat.inode),
            deviceID: stat.deviceID,
            destination: "/Applications/CmdRack.app/Contents/Helpers/cmdrack"
        )
        #expect(try UnsafeDarwinBridge.unlinkSymlinkIfMatching(atPath: linkURL.path, expected: rightIdentity) == true)
        #expect(try UnsafeDarwinBridge.unlinkSymlinkIfMatching(atPath: linkURL.path, expected: rightIdentity) == false)
    }

    @Test("Validates expectedSymlinkTarget under Claude Desktop config lock and rejects symlink retargeting")
    func claudeDesktopExpectedSymlinkTargetGuard() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "claude-symlink-target")
        defer { try? FileManager.default.removeItem(at: root) }

        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let (bundleURL, _) = try createFakeCmdRackBundle(in: userApps)
        let adapter = AIClientConfigAdapter(paths: paths)

        try FileManager.default.createDirectory(
            at: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let targetA = root.appendingPathComponent("claude-a.json")
        let targetB = root.appendingPathComponent("claude-b.json")
        try #"{"theme":"dark"}"#.write(to: targetA, atomically: true, encoding: .utf8)
        try #"{"theme":"light"}"#.write(to: targetB, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: paths.claudeDesktopConfigURL.path,
            withDestinationPath: targetA.path
        )

        // 1. Mismatched expectedSymlinkTarget rejects with `.configSymlinkDetected` without modifying either target.
        do {
            _ = try adapter.registerClaudeDesktop(
                appBundleURL: bundleURL,
                allowSymlinkTargetWrite: true,
                expectedSymlinkTarget: targetB.path
            )
            Issue.record("Expected configSymlinkDetected when expectedSymlinkTarget does not match live target.")
        } catch let .configSymlinkDetected(_, actualTarget) {
            #expect(actualTarget == targetA.path)
        }
        #expect(try String(contentsOf: targetA, encoding: .utf8) == #"{"theme":"dark"}"#)
        #expect(try String(contentsOf: targetB, encoding: .utf8) == #"{"theme":"light"}"#)

        // 2. Symlink retargeted mid-commit (between prepare and commit) also rejects cleanly!
        do {
            _ = try adapter.registerClaudeDesktop(
                appBundleURL: bundleURL,
                allowSymlinkTargetWrite: true,
                expectedSymlinkTarget: targetA.path,
                onBeforeCommitForTesting: {
                    try? FileManager.default.removeItem(at: paths.claudeDesktopConfigURL)
                    try? FileManager.default.createSymbolicLink(
                        atPath: paths.claudeDesktopConfigURL.path,
                        withDestinationPath: targetB.path
                    )
                }
            )
            Issue.record("Expected configSymlinkDetected when symlink retargets before commit.")
        } catch let .configSymlinkDetected(_, actualTarget) {
            #expect(actualTarget == targetB.path)
        }
        #expect(try String(contentsOf: targetA, encoding: .utf8) == #"{"theme":"dark"}"#)
        #expect(try String(contentsOf: targetB, encoding: .utf8) == #"{"theme":"light"}"#)

        // 3. Matching expectedSymlinkTarget succeeds for both register and unregister.
        let registered = try adapter.registerClaudeDesktop(
            appBundleURL: bundleURL,
            allowSymlinkTargetWrite: true,
            expectedSymlinkTarget: targetB.path
        )
        guard case let .applied(writtenURL, _, _, changed) = registered else {
            Issue.record("Expected .applied when expectedSymlinkTarget matches.")
            return
        }
        #expect(changed == true)
        #expect(writtenURL.standardizedFileURL.path == targetB.resolvingSymlinksInPath().standardizedFileURL.path)

        let unregistered = try adapter.unregisterClaudeDesktop(
            allowSymlinkTargetWrite: true,
            expectedSymlinkTarget: targetB.path
        )
        guard case let .applied(_, _, _, removed) = unregistered else {
            Issue.record("Expected .applied on matching symlink unregister.")
            return
        }
        #expect(removed == true)
    }
}

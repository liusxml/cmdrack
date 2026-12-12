import Foundation
import Testing

@testable import RackCore

private actor RecordingPresetInstaller: PresetPackageInstalling {
    struct Call: Equatable, Sendable {
        let token: String
        let kind: PackageKind
    }

    private(set) var calls: [Call] = []
    var shouldFailToken: String?

    func installPresetPackage(token: String, kind: PackageKind) async throws(RackError) {
        calls.append(Call(token: token, kind: kind))
        if shouldFailToken == token {
            throw .commandFailed(command: "brew install \(token)", exitCode: 1, stderrSummary: "simulated failure")
        }
    }
}

private struct MockZshRunner: CommandRunning {
    let handler: @Sendable (CommandSpec) async throws(RackError) -> CommandOutput

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        try await handler(spec)
    }
}

@Suite("ShellConfigStore")
struct ShellConfigStoreTests {
    private func makeIsolatedWorkspace(
        prefix: String,
        environment: [String: String] = [:]
    ) throws -> (root: URL, paths: AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-shell-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root, environment: environment))
    }

    private func loadFixtureText(named name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - 1. Subshell-Free Zsh Startup Chain Scanning

    @Test("Scans sample_zshrc fixture for out-of-order brew/vfox, exact conflict lines, exports, and redaction")
    func scanSampleZshrcFixture() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "fixture")
        defer { try? FileManager.default.removeItem(at: root) }

        let fixtureContent = try loadFixtureText(named: "sample_zshrc")
        try fixtureContent.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        let store = ShellConfigStore(paths: paths)
        let result = try store.scanStartupChain()

        #expect(result.files.count == 3)
        #expect(result.files[0].role == .zshenv)
        #expect(result.files[0].exists == false)
        #expect(result.files[1].role == .zprofile)
        #expect(result.files[1].exists == false)
        #expect(result.files[2].role == .zshrc)
        #expect(result.files[2].exists == true)
        #expect(result.files[2].isSymlink == false)

        // Exact out-of-order init detection (vfox line 20 < brew line 21).
        #expect(result.initOrderStatus == .outOfOrder)
        #expect(result.vfoxActivateLocations.count == 1)
        #expect(result.vfoxActivateLocations[0].lineNumber == 20)
        #expect(result.brewShellenvLocations.count == 1)
        #expect(result.brewShellenvLocations[0].lineNumber == 21)
        #expect(result.brewShellenvLocations[0].isConditionalGuard == false)

        // Exact conflict file + line numbers; commented `# export NVM_DIR=...` on line 3 must be ignored.
        let nvmLines = result.conflicts.filter { $0.manager == "nvm" }.map(\.lineNumber)
        let pyenvLines = result.conflicts.filter { $0.manager == "pyenv" }.map(\.lineNumber)
        #expect(nvmLines == [14, 15])
        #expect(pyenvLines == [16, 17])
        #expect(result.conflicts.allSatisfy { $0.fileRole == .zshrc && $0.filePath == paths.targetZshrcURL.path })

        // Literal exports vs dynamic expressions + PATH detection + token redaction in preview.
        #expect(result.effectiveLiteralExports["EDITOR"] == "nvim")
        #expect(result.effectiveLiteralExports["VFOX_HOME"] == "/opt/custom/vfox")
        #expect(result.effectiveLiteralExports["HOMEBREW_CASK_OPTS"] == "--appdir=/Applications")
        #expect(result.dynamicExportNames.contains("DYNAMIC_HOST"))
        #expect(result.pathDefinitions.count == 1)
        #expect(result.pathDefinitions[0].lineNumber == 11)

        #expect(!result.targetZshrcPreview.contains("ghp_examplefixturetoken1234567890"))
        #expect(result.targetZshrcPreview.contains("[REDACTED]"))
        #expect(result.hasManagedFence == false)
        #expect(result.diagnosticSummary.contains("Out-of-order"))
        #expect(result.diagnosticSummary.contains("nvm"))
        #expect(result.diagnosticSummary.contains("pyenv"))
    }

    @Test("Startup chain scanner handles multi-file ordering, conditional brew guard, and all 10 conflict managers")
    func scanMultiFileChainAndAllManagers() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "chain")
        defer { try? FileManager.default.removeItem(at: root) }

        // .zshenv -> .zprofile (brew) -> .zshrc (vfox + guarded brew + all conflict managers).
        try """
        export XDG_CONFIG_HOME="/opt/xdg" # trailing comment
        export QUOTED_PLAIN="plain_value"
        export UNQUOTED_PLAIN=hello
        export INTERP_VAR="$HOME/bin"
        path+=(/opt/extra/bin)
        """.write(to: paths.targetZshenvURL, atomically: true, encoding: .utf8)

        try """
        eval "$(/opt/homebrew/bin/brew shellenv)"
        """.write(to: paths.targetZprofileURL, atomically: true, encoding: .utf8)

        try """
        eval "$(vfox activate zsh)"
        [[ -x /opt/homebrew/bin/brew && ":$PATH:" != *":/opt/homebrew/bin:"* ]] && eval "$(/opt/homebrew/bin/brew shellenv)"
        export NVM_DIR="$HOME/.nvm"
        export PYENV_ROOT="$HOME/.pyenv"
        source "$HOME/miniconda3/etc/profile.d/conda.sh"
        eval "$(mise activate zsh)"
        export ASDF_DIR="$HOME/.asdf"
        export SDKMAN_DIR="$HOME/.sdkman"
        eval "$(rbenv init -)"
        eval "$(jenv init -)"
        eval "$(fnm env)"
        export VOLTA_HOME="$HOME/.volta"
        # >>> cmdrack initialize >>>
        [ -f "$HOME/.config/cmdrack/shell.zsh" ] && source "$HOME/.config/cmdrack/shell.zsh"
        # <<< cmdrack initialize <<<
        """.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        let store = ShellConfigStore(paths: paths)
        let result = try store.scanStartupChain()

        // brew in .zprofile precedes vfox in .zshrc, and later brew is conditionally guarded -> .optimal!
        #expect(result.initOrderStatus == .optimal)
        #expect(result.hasManagedFence == true)
        #expect(result.effectiveLiteralExports["XDG_CONFIG_HOME"] == "/opt/xdg")
        #expect(result.effectiveLiteralExports["QUOTED_PLAIN"] == "plain_value")
        #expect(result.effectiveLiteralExports["UNQUOTED_PLAIN"] == "hello")
        #expect(result.dynamicExportNames.contains("INTERP_VAR"))
        #expect(result.pathDefinitions.count == 1)
        #expect(result.pathDefinitions[0].fileRole == .zshenv)

        let detectedManagers = Set(result.conflicts.map(\.manager))
        let expectedManagers: Set<String> = [
            "nvm", "pyenv", "conda", "mise", "asdf", "sdkman", "rbenv", "jenv", "fnm", "volta",
        ]
        #expect(detectedManagers == expectedManagers)
        #expect(result.diagnosticSummary.contains("Init order OK"))
        #expect(result.diagnosticSummary.contains("CmdRack managed fence is active"))
    }

    @Test("Startup chain scanner reports missingBrew, missingVfox, bothMissing, and symlinked .zshrc")
    func scanOrderStatusVariantsAndSymlinkSnapshot() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "variants")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ShellConfigStore(paths: paths)

        // 1. Both missing when no startup files exist.
        let emptyScan = try store.scanStartupChain()
        #expect(emptyScan.initOrderStatus == .bothMissing)
        #expect(emptyScan.diagnosticSummary.contains("Neither"))

        // 2. Missing vfox (only brew shellenv).
        try #"eval "$(/opt/homebrew/bin/brew shellenv)""#
            .write(to: paths.targetZprofileURL, atomically: true, encoding: .utf8)
        let missingVfoxScan = try store.scanStartupChain()
        #expect(missingVfoxScan.initOrderStatus == .missingVfox)
        #expect(missingVfoxScan.diagnosticSummary.contains("Missing vfox"))

        // 3. Missing brew (only vfox via symlinked .zshrc).
        try FileManager.default.removeItem(at: paths.targetZprofileURL)
        let dotfilesDir = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        let realZshrc = dotfilesDir.appendingPathComponent("zshrc")
        try #"eval "$(vfox activate zsh)""#.write(to: realZshrc, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: paths.targetZshrcURL, withDestinationURL: realZshrc)

        let missingBrewScan = try store.scanStartupChain()
        #expect(missingBrewScan.initOrderStatus == .missingBrew)
        #expect(missingBrewScan.diagnosticSummary.contains("Missing brew"))
        let zshrcSnap = try #require(missingBrewScan.files.first { $0.role == .zshrc })
        #expect(zshrcSnap.isSymlink == true)
        #expect(zshrcSnap.symlinkTarget == realZshrc.path)
    }

    // MARK: - 2. Managed `shell.zsh` Rendering, Validation & Atomic Writes

    @Test("Renders shell.zsh in exact 5-section order with safe POSIX quoting and collision-safe functions")
    func renderManagedShellFiveSections() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "render")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ShellConfigStore(paths: paths)
        let entries: [ShellEntry] = [
            ShellEntry(kind: .env, name: "APP_ENV", value: "dev's $(rm -rf /) $HOME", sortOrder: 2),
            ShellEntry(kind: .env, name: "DISABLED_VAR", value: "ignored", enabled: false, sortOrder: 1),
            ShellEntry(kind: .presetInit, name: "starship", value: "", presetID: "starship", sortOrder: 1),
            ShellEntry(kind: .presetInit, name: "zoxide", value: "", presetID: "zoxide", sortOrder: 2),
            ShellEntry(kind: .presetInit, name: "empty-unknown", value: "", presetID: "unknown", sortOrder: 3),
            ShellEntry(kind: .alias, name: "gs", value: "git status 'short'", sortOrder: 1),
        ]
        let aliases: [LaunchAlias] = [
            LaunchAlias(
                alias: "ce",
                targetPath: "/Applications/CotEditor.app",
                origin: .autoCask,
                enabled: true,
                syncTerminalFunc: true
            ),
            LaunchAlias(
                alias: "dg",
                targetPath: "/Applications/DataGrip.app",
                origin: .manual,
                enabled: true,
                syncTerminalFunc: false
            ),
            LaunchAlias(
                alias: "off",
                targetPath: "/Applications/Off.app",
                origin: .manual,
                enabled: false,
                syncTerminalFunc: true
            ),
        ]

        let script = try store.renderManagedShellScript(entries: entries, launchAliases: aliases)

        // Verify strict 5-section ordering.
        let s1 = try #require(script.range(of: "# [1/5] Homebrew Environment"))
        let s2 = try #require(script.range(of: "# [2/5] Managed Environment Variables"))
        let s3 = try #require(script.range(of: "# [3/5] Modern CLI Tool Presets"))
        let s4 = try #require(script.range(of: "# [4/5] vfox Runtime Manager"))
        let s5 = try #require(script.range(of: "# [5/5] Custom Aliases & Quick-Launch Functions"))
        #expect(s1.lowerBound < s2.lowerBound)
        #expect(s2.lowerBound < s3.lowerBound)
        #expect(s3.lowerBound < s4.lowerBound)
        #expect(s4.lowerBound < s5.lowerBound)

        // Section 1 conditional brew shellenv.
        #expect(script.contains(#"[[ -x /opt/homebrew/bin/brew && ":$PATH:" != *":/opt/homebrew/bin:"* ]]"#))
        // Section 2 POSIX single-quoting & disabled filtering.
        #expect(script.contains("export APP_ENV='dev'\\''s $(rm -rf /) $HOME'"))
        #expect(!script.contains("DISABLED_VAR"))
        // Section 3 preset initializers.
        #expect(script.contains(#"(( $+commands[starship] )) && eval "$(starship init zsh)""#))
        #expect(script.contains(#"(( $+commands[zoxide] )) && eval "$(zoxide init zsh)""#))
        // Section 4 vfox activate zsh.
        #expect(script.contains(#"(( $+commands[vfox] )) && eval "$(vfox activate zsh)""#))
        // Section 5 aliases + collision-safe function only for enabled && syncTerminalFunc.
        #expect(script.contains("alias gs='git status '\\''short'\\'''"))
        #expect(
            script.contains(
                "(( ! $+commands[ce] && ! $+aliases[ce] && ! $+builtins[ce] && ! $+functions[ce] )) "
                    + "&& function ce { open -a '/Applications/CotEditor.app' \"$@\"; }"
            )
        )
        #expect(!script.contains("function dg"))
        #expect(!script.contains("function off"))

        // Custom HOMEBREW_PREFIX rendering path.
        let customPaths = AppPaths.isolated(root: root, environment: ["HOMEBREW_PREFIX": "/opt/my brew"])
        let customStore = ShellConfigStore(paths: customPaths)
        let customScript = try customStore.renderManagedShellScript(entries: [])
        #expect(customScript.contains("'/opt/my brew/bin/brew'"))
    }

    @Test("Rejects invalid env var identifiers, PATH/HOME/SHELL overwrites, invalid aliases, and NUL bytes")
    func validationGuards() throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShellConfigStore(paths: paths)

        for badName in ["", "1BAD", "FOO-BAR", "FOO BAR", "FOO$1"] {
            do {
                _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .env, name: badName, value: "ok")])
                Issue.record("Expected invalidEnvVarName for '\(badName)'.")
            } catch let .invalidEnvVarName(name) {
                #expect(name == badName)
            }
        }

        for protected in ["PATH", "HOME", "SHELL"] {
            do {
                _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .env, name: protected, value: "/x")])
                Issue.record("Expected forbiddenEnvVarOverwrite for '\(protected)'.")
            } catch let .forbiddenEnvVarOverwrite(name) {
                #expect(name == protected)
            }
        }

        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .env, name: "OK_VAR", value: "a\0b")])
        }
        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .presetInit, name: "p", value: "x\0y")])
        }
        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .alias, name: "1bad", value: "echo hi")])
        }
        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(entries: [ShellEntry(kind: .alias, name: "ok", value: "a\0b")])
        }
        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(
                entries: [],
                launchAliases: [LaunchAlias(alias: "bad;cmd", targetPath: "/Applications/A.app", origin: .manual)]
            )
        }
        #expect(throws: RackError.self) {
            _ = try store.renderManagedShellScript(
                entries: [],
                launchAliases: [LaunchAlias(alias: "ok", targetPath: "/Applications/A\0.app", origin: .manual)]
            )
        }
    }

    @Test(
        "Validates shell.zsh with real /bin/zsh -n, backs up previous file, publishes event, and rolls back on syntax error"
    )
    func writeManagedShellWithRealZshSyntaxValidation() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "zsh-write")
        defer { try? FileManager.default.removeItem(at: root) }

        let bus = RackEventBus()
        let stream = await bus.subscribe()
        let eventCollector = Task<[RackDomainEvent], Never> {
            var collected: [RackDomainEvent] = []
            for await event in stream {
                collected.append(event)
                if collected.count >= 2 {
                    break
                }
            }
            return collected
        }

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let store = ShellConfigStore(
            paths: paths,
            commandRunner: StructuredPipeRunner(paths: paths),
            eventBus: bus,
            stateStore: stateStore
        )

        // Initial preview & write via real `/bin/zsh -n`.
        let entries = [
            ShellEntry(kind: .env, name: "CMDRACK_ENV", value: "test's ok"),
            ShellEntry(kind: .presetInit, name: "fzf", value: "", presetID: "fzf"),
            ShellEntry(kind: .alias, name: "ll", value: "ls -la"),
        ]
        let aliases = [
            LaunchAlias(alias: "ce", targetPath: "/Applications/CotEditor.app", origin: .autoCask)
        ]

        let preview1 = try store.previewManagedShellScript(entries: entries, launchAliases: aliases)
        #expect(preview1.hasChanges == true)
        #expect(preview1.unifiedDiff.contains("+++ b/shell.zsh"))

        let fixedDate1 = Date(timeIntervalSince1970: 1_797_000_000)
        let write1 = try await store.writeManagedShellScript(entries: entries, launchAliases: aliases, now: fixedDate1)
        #expect(write1.backupURL == nil)
        #expect(write1.changed == true)
        #expect(UnsafeDarwinBridge.inspectPath(paths.managedShellFileURL.path).permissions == 0o600)

        // Second write via StateStore sync creates a backup of the previous `shell.zsh`.
        try stateStore.upsertShellEntry(ShellEntry(kind: .env, name: "SECOND_VAR", value: "2"))
        try stateStore.upsertLaunchAlias(
            LaunchAlias(alias: "ct", targetPath: "/Applications/CotEditor.app", origin: .manual))
        let fixedDate2 = Date(timeIntervalSince1970: 1_797_000_060)
        let write2 = try await store.syncManagedShellFromStateStore(now: fixedDate2)
        let backupURL = try #require(write2.backupURL)
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
        #expect(try String(contentsOf: backupURL, encoding: .utf8).contains("CMDRACK_ENV"))
        #expect(try String(contentsOf: paths.managedShellFileURL, encoding: .utf8).contains("SECOND_VAR"))

        // Real `/bin/zsh -n` rejects broken syntax WITHOUT touching existing `shell.zsh`.
        let previousValidContent = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        let brokenEntries = [
            ShellEntry(kind: .presetInit, name: "broken", value: "if [[ -n 'unterminated")
        ]
        do {
            _ = try await store.writeManagedShellScript(entries: brokenEntries)
            Issue.record("Expected shellSyntaxInvalid for broken Zsh syntax.")
        } catch let .shellSyntaxInvalid(stderr) {
            #expect(!stderr.isEmpty)
        }
        let afterFailedContent = try String(contentsOf: paths.managedShellFileURL, encoding: .utf8)
        #expect(afterFailedContent == previousValidContent)

        // Mock runner returning non-zero exit code directly also throws shellSyntaxInvalid.
        let nonZeroMock = MockZshRunner { spec in
            #expect(spec.executablePath == "/bin/zsh")
            #expect(spec.arguments.first == "-n")
            return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data("mock parse error".utf8), durationMS: 1)
        }
        let mockStore = ShellConfigStore(paths: paths, commandRunner: nonZeroMock)
        do {
            _ = try await mockStore.writeManagedShellScript(entries: [])
            Issue.record("Expected shellSyntaxInvalid from mock non-zero exit.")
        } catch let .shellSyntaxInvalid(stderr) {
            #expect(stderr.contains("mock parse error"))
        }

        // Calling syncManagedShellFromStateStore without a StateStore throws databaseError.
        do {
            _ = try await mockStore.syncManagedShellFromStateStore()
            Issue.record("Expected databaseError when stateStore is nil.")
        } catch .databaseError {
            // Expected.
        }

        await bus.finishAll()
        let events = await eventCollector.value
        #expect(events.count == 2)
        #expect(events[0] == .shellConfigChanged(timestamp: fixedDate1))
        #expect(events[1] == .shellConfigChanged(timestamp: fixedDate2))
    }

    @Test("Blocks symlinked shell.zsh or managed shell directory")
    func blocksSymlinkedManagedShellFile() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "shell-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let outside = root.appendingPathComponent("outside.zsh")
        try "# outside\n".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: paths.managedShellDirURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.managedShellFileURL, withDestinationURL: outside)

        let store = ShellConfigStore(paths: paths)
        do {
            _ = try await store.writeManagedShellScript(entries: [])
            Issue.record("Expected configSymlinkDetected for symlinked shell.zsh.")
        } catch let .configSymlinkDetected(path, target) {
            #expect(path == paths.managedShellFileURL.path)
            #expect(target == outside.path)
        }
    }

    // MARK: - 3. Target `.zshrc` Fenced-Block Injection, Symlink Guard & Clean Removal

    @Test("Injects managed fence idempotently, preserves user lines, backs up, and removes cleanly")
    func zshrcFenceInjectAndRemove() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "zshrc-fence")
        defer { try? FileManager.default.removeItem(at: root) }

        let userContent = """
            # User custom header
            export MY_SETTING='keep-me'
            alias hi='echo hello'
            """ + "\n"
        try userContent.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        let store = ShellConfigStore(paths: paths, commandRunner: StructuredPipeRunner(paths: paths))

        // Preview before injection.
        let injectPreview = try store.previewManagedFenceInjection()
        #expect(injectPreview.hasChanges == true)
        #expect(injectPreview.unifiedDiff.contains("+\(ShellConfigStore.fenceStartMarker)"))

        // First injection.
        let t1 = Date(timeIntervalSince1970: 1_797_100_000)
        let first = try await store.injectManagedFenceIntoZshrc(now: t1)
        #expect(first.changed == true)
        #expect(first.backupURL != nil)
        let afterFirst = try String(contentsOf: paths.targetZshrcURL, encoding: .utf8)
        #expect(afterFirst.hasPrefix(userContent))
        #expect(afterFirst.contains(ShellConfigStore.fenceStartMarker))
        #expect(afterFirst.contains(#"source "$HOME/.config/cmdrack/shell.zsh""#))
        #expect(afterFirst.contains(ShellConfigStore.fenceEndMarker))

        // Second injection is strictly idempotent (`changed == false`).
        let second = try await store.injectManagedFenceIntoZshrc(now: t1.addingTimeInterval(10))
        #expect(second.changed == false)
        #expect(second.backupURL == nil)
        #expect(try String(contentsOf: paths.targetZshrcURL, encoding: .utf8) == afterFirst)

        // Updating a stale fence inside `.zshrc` replaces ONLY the fenced block.
        let staleFenced = """
            # Top line
            # >>> cmdrack initialize >>>
            # old content
            # <<< cmdrack initialize <<<
            # Bottom line
            """ + "\n"
        try staleFenced.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)
        let refreshed = try await store.injectManagedFenceIntoZshrc(now: t1.addingTimeInterval(20))
        #expect(refreshed.changed == true)
        #expect(refreshed.renderedContent.contains("# Top line\n"))
        #expect(refreshed.renderedContent.contains("# Bottom line\n"))
        #expect(!refreshed.renderedContent.contains("# old content"))

        // Removal preview & clean removal restores surrounding user lines.
        let removePreview = try store.previewManagedFenceRemoval()
        #expect(removePreview.hasChanges == true)
        #expect(removePreview.unifiedDiff.contains("-\(ShellConfigStore.fenceStartMarker)"))

        let removed = try await store.removeManagedFenceFromZshrc(now: t1.addingTimeInterval(30))
        #expect(removed.changed == true)
        #expect(removed.backupURL != nil)
        #expect(!removed.renderedContent.contains(ShellConfigStore.fenceStartMarker))
        #expect(removed.renderedContent.contains("# Top line\n"))
        #expect(removed.renderedContent.contains("# Bottom line\n"))

        // Removing again when fence is absent is a clean no-op.
        let removeAgain = try await store.removeManagedFenceFromZshrc(now: t1.addingTimeInterval(40))
        #expect(removeAgain.changed == false)
    }

    @Test("Enforces symlink guard on .zshrc and preserves symlink when allowSymlinkTargetWrite is true")
    func zshrcSymlinkGuardAndUnclosedFence() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "zshrc-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let dotfilesDir = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        let realZshrc = dotfilesDir.appendingPathComponent("zshrc")
        try "export DOTFILES_OK='1'\n".write(to: realZshrc, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: paths.targetZshrcURL, withDestinationURL: realZshrc)

        let store = ShellConfigStore(paths: paths, commandRunner: StructuredPipeRunner(paths: paths))

        // Blocked by default.
        do {
            _ = try await store.injectManagedFenceIntoZshrc(allowSymlinkTargetWrite: false)
            Issue.record("Expected configSymlinkDetected on symlinked .zshrc.")
        } catch let .configSymlinkDetected(path, target) {
            #expect(path == paths.targetZshrcURL.path)
            #expect(target == realZshrc.path)
        }

        // Allowed explicitly: updates target while keeping `~/.zshrc` as a symlink!
        let allowed = try await store.injectManagedFenceIntoZshrc(allowSymlinkTargetWrite: true)
        #expect(allowed.changed == true)
        #expect(UnsafeDarwinBridge.inspectPath(paths.targetZshrcURL.path).isSymlink == true)
        let targetContent = try String(contentsOf: realZshrc, encoding: .utf8)
        #expect(targetContent.contains("export DOTFILES_OK='1'"))
        #expect(targetContent.contains(ShellConfigStore.fenceStartMarker))

        // Unclosed fence marker raises shellSyntaxInvalid without mutating file.
        try "# >>> cmdrack initialize >>>\nexport BROKEN='1'\n".write(to: realZshrc, atomically: true, encoding: .utf8)
        do {
            _ = try store.previewManagedFenceInjection()
            Issue.record("Expected shellSyntaxInvalid for unclosed fence.")
        } catch .shellSyntaxInvalid {
            // Expected.
        }
    }

    @Test("Injecting fence into missing .zshrc creates a valid 4-line file; removing leaves empty clean file")
    func zshrcFenceCreationWhenMissing() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "zshrc-new")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ShellConfigStore(paths: paths, commandRunner: StructuredPipeRunner(paths: paths))
        let created = try await store.injectManagedFenceIntoZshrc()
        #expect(created.changed == true)
        #expect(created.backupURL == nil)
        #expect(created.renderedContent == ShellConfigStore.managedFencedBlock + "\n")

        let removed = try await store.removeManagedFenceFromZshrc()
        #expect(removed.changed == true)
        #expect(removed.renderedContent == "")
    }

    // MARK: - 4. Preset Catalog & BrewService Delegation

    @Test("Preset catalog aligns with design spec and delegates installation via PresetPackageInstalling")
    func presetCatalogAndDelegation() async throws {
        let (root, paths) = try makeIsolatedWorkspace(prefix: "presets")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let stateStore = StateStore(databaseManager: dbManager)
        let store = ShellConfigStore(paths: paths, stateStore: stateStore)
        let installer = RecordingPresetInstaller()

        let expectedIDs: Set<String> = [
            "ghostty", "iterm2", "starship", "zoxide", "fzf", "atuin",
            "direnv", "eza", "bat", "ripgrep", "fd", "jq",
        ]
        #expect(Set(ShellConfigStore.builtInPresets.map(\.id)) == expectedIDs)

        // Install starship with companion Nerd Font cask -> delegates both and persists presetInit entry.
        let starship = try await store.installPreset(
            id: "starship",
            includeCompanionCask: true,
            using: installer
        )
        #expect(starship.brewToken == "starship")
        #expect(starship.companionCaskToken == "font-jetbrains-mono-nerd-font")

        let calls = await installer.calls
        #expect(
            calls == [
                RecordingPresetInstaller.Call(token: "starship", kind: .formula),
                RecordingPresetInstaller.Call(token: "font-jetbrains-mono-nerd-font", kind: .cask),
            ]
        )

        let persistedPresets = try stateStore.listShellEntries(kind: .presetInit)
        #expect(persistedPresets.count == 1)
        #expect(persistedPresets[0].presetID == "starship")

        // Unknown preset throws commandFailed.
        do {
            _ = try await store.installPreset(id: "nonexistent-tool", using: installer)
            Issue.record("Expected error for unknown preset ID.")
        } catch .commandFailed {
            // Expected.
        }
    }
}

import Foundation
import Testing

@testable import RackCore

private func makeBundleTestRoot() throws -> (URL, AppPaths) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-bundle-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, AppPaths.isolated(root: root))
}

@Suite("BrewBundleOrchestrator & Config Rollback Tests")
struct BrewBundleOrchestratorTests {
    @Test("Rejects 100% of malicious Brewfile corpus with zero temp files emitted")
    func rejectsMaliciousCorpus() throws {
        let (root, paths) = try makeBundleTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let corpusURL = try #require(
            Bundle.module.url(
                forResource: "malicious_brewfile_corpus", withExtension: "txt", subdirectory: "Fixtures"
            )
        )
        let corpus = try String(contentsOf: corpusURL, encoding: .utf8)
        let orchestrator = BrewBundleOrchestrator(paths: paths)
        let plan = orchestrator.plan(brewfileContent: corpus)

        #expect(!plan.isSafe)
        #expect(plan.formulae.isEmpty)
        #expect(plan.casks.isEmpty)
        #expect(plan.taps.isEmpty)
        #expect(plan.rejections.count >= 20)
        #expect(plan.sanitizedBrewfileText.isEmpty)

        #expect(throws: RackError.self) {
            _ = try orchestrator.prepareExecution(for: plan)
        }
    }

    @Test("Rejects non-ASCII-identifier option keys and quotes unsafe keys/symbols in emitter")
    func rejectsQuotedOptionKeyInjectionAndDefendsEmitter() {
        let injectedKey = "x: 1, }; system('id'); { y"
        let unsafeCases = [
            "brew \"jq\", \"\(injectedKey)\" => true",
            "brew \"jq\", \"a-b\" => true",
            "brew \"jq\", \"é\" => true",
            "brew \"jq\", \"\" => true",
            "brew \"jq\", \"if\" => true",
            "mas \"Xcode\", id: system(\"id\")",
            "brew \"jq\", link: true\nbrew \"fd\", \"x: 1\" => false",
        ]
        let orchestrator = BrewBundleOrchestrator(
            paths: AppPaths.isolated(root: FileManager.default.temporaryDirectory)
        )
        for input in unsafeCases {
            let parsed = BrewfileASTParser.parse(input)
            #expect(!parsed.isSafe, "Expected rejection for: \(input)")
            let rendered = orchestrator.plan(brewfileContent: input)
            #expect(!rendered.isSafe)
            #expect(rendered.sanitizedBrewfileText.isEmpty)
        }

        // Valid ASCII-identifier quoted key remains allowed.
        let validQuoted = BrewfileASTParser.parse("brew \"jq\", \"restart_service\" => :changed")
        #expect(validQuoted.isSafe)
        #expect(validQuoted.entries.count == 1)
        let validPlan = orchestrator.plan(brewfileContent: "brew \"jq\", \"restart_service\" => :changed")
        #expect(validPlan.sanitizedBrewfileText == "brew 'jq', restart_service: :changed\n")

        // Defense-in-depth: direct renderSanitizedBrewfile never emits unsafe keys or symbols unquoted.
        let forgedEntry = BrewfileEntry(
            kind: .brew,
            name: "jq",
            options: [injectedKey: .symbol("a'); system('id")],
            lineNumber: 1
        )
        let emitted = BrewBundleOrchestrator.renderSanitizedBrewfile(
            taps: [], caskArgs: [], formulae: [forgedEntry], casks: []
        )
        #expect(emitted == #"brew 'jq', 'x: 1, }; system(\'id\'); { y' => :'a\'); system(\'id'"# + "\n")
        #expect(!emitted.contains(", x: 1, };"))

        // Strict per-directive allowlists, tap URL protocol restriction, ADR-5 cmdrack block, hash braces, control strip.
        let disallowed = [
            "brew \"jq\", postinstall: \"id\"",
            "brew \"jq\", version_file: true",
            "brew \"jq\", trusted: true",
            "brew \"jq\", greedy: true",
            "cask \"coteditor\", no_quarantine: true",
            "cask \"coteditor\", link: true",
            "cask_args postinstall: \"id\"",
            "tap \"owner/repo\", remote_url: \"ext::sh -c id\"",
            "tap \"owner/repo\", \"http://example.com/tap.git\"",
            "tap \"owner/repo\", \"git://example.com/tap.git\"",
            "cask \"cmdrack\"",
            "cask \"homebrew/cask/cmdrack\"",
        ]
        for line in disallowed {
            let plan = orchestrator.plan(brewfileContent: line)
            #expect(!plan.isSafe, "Expected rejection for: \(line)")
            #expect(plan.sanitizedBrewfileText.isEmpty)
        }
        let hashEntry = BrewfileEntry(
            kind: .cask, name: "foo",
            options: ["args": .hash(["appdir": .string("/Applications")])], lineNumber: 1
        )
        #expect(
            BrewBundleOrchestrator.renderSanitizedBrewfile(taps: [], caskArgs: [], formulae: [], casks: [hashEntry])
                == "cask 'foo', args: { appdir: '/Applications' }\n"
        )
        #expect(BrewfileASTParser.rubySingleQuoted("a\0b\nc\rd\u{2028}e") == "'abcde'")
        let badTap = BrewfileEntry(
            kind: .tap, name: "owner/repo",
            options: ["remote_url": .string("ext::sh -c id")], lineNumber: 1
        )
        #expect(
            BrewBundleOrchestrator.renderSanitizedBrewfile(taps: [badTap], caskArgs: [], formulae: [], casks: [])
                == "tap 'owner/repo'\n"
        )
    }

    @Test("Strips all 10 non-Brew extensions, diverts runtimes to vfox, escapes quotes, and omits --formula")
    func stripsExtensionsDivertsRuntimesAndPreparesTempFile() throws {
        let (root, paths) = try makeBundleTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let brewfile = """
            # Sample safe Brewfile
            tap "homebrew/bundle", "https://github.com/Homebrew/homebrew-bundle"
            cask_args appdir: "/Applications"
            brew "jq", restart_service: :changed, link: true, conflicts_with: ["gojq"]
            brew("ripgrep")
            brew "node"
            brew "python@3.13"
            cask 'coteditor', greedy: false
            mas "Xcode", id: 497799835
            whalebrew "whalebrew/wget"
            vscode "ms-python.python"
            go "golang.org/x/tools/cmd/goimports"
            cargo "bat"
            uv "ruff"
            flatpak "org.mozilla.firefox"
            krew "ctx"
            npm "typescript"
            gem "bundler"
            """

        let orchestrator = BrewBundleOrchestrator(paths: paths)
        let plan = orchestrator.plan(brewfileContent: brewfile)
        #expect(plan.isSafe)
        #expect(plan.taps.map(\.name) == ["homebrew/bundle"])
        #expect(plan.caskArgs.count == 1)
        #expect(plan.formulae.map(\.name) == ["jq", "ripgrep"])
        #expect(plan.casks.map(\.name) == ["coteditor"])
        #expect(Set(plan.vfoxRedirects.compactMap(\.vfoxPlugin)) == ["nodejs", "python"])

        let strippedKinds = Set(plan.strippedExtensions.map(\.kind))
        #expect(strippedKinds == BrewfileASTParser.strippedExtensionNames)
        #expect(plan.strippedExtensions.count == 10)

        // Single-quoted emission escapes `\` and `'`.
        #expect(BrewfileASTParser.rubySingleQuoted("a'b\\c") == #"'a\'b\\c'"#)
        #expect(
            plan.sanitizedBrewfileText.contains("tap 'homebrew/bundle', 'https://github.com/Homebrew/homebrew-bundle'"))
        #expect(plan.sanitizedBrewfileText.contains("brew 'jq'"))
        #expect(plan.sanitizedBrewfileText.contains("cask 'coteditor'"))
        #expect(!plan.sanitizedBrewfileText.contains("brew 'node'"))
        #expect(!plan.sanitizedBrewfileText.contains("mas "))

        // Temp file written atomically at 0600 inside 0700 dir; NO --formula flag!
        let pkg = try orchestrator.prepareExecution(for: plan)
        defer { BrewBundleOrchestrator.cleanupTempBrewfile(at: pkg.tempBrewfileURL) }
        #expect(UnsafeDarwinBridge.inspectPath(pkg.tempBrewfileURL.path).permissions == 0o600)
        #expect(
            UnsafeDarwinBridge.inspectPath(pkg.tempBrewfileURL.deletingLastPathComponent().path).permissions == 0o700)
        #expect(pkg.descriptor.arguments == ["bundle", "install", "--file=\(pkg.tempBrewfileURL.path)"])
        #expect(!pkg.descriptor.arguments.contains("--formula"))
        #expect(!pkg.descriptor.arguments.contains("list"))
        #expect(pkg.descriptor.lane == .laneBPTY)

        // Symlinked Brewfile rejected cleanly.
        let outside = root.appendingPathComponent("real.Brewfile")
        try Data("brew \"jq\"\n".utf8).write(to: outside)
        let link = root.appendingPathComponent("link.Brewfile")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)
        #expect(throws: RackError.self) { _ = try orchestrator.readAndPlan(from: link) }
    }

    @Test("Granular write permission probe, App Management TCC guidance, and cask --adopt arguments")
    func permissionsTCCAndAdoptFlag() throws {
        let (root, _) = try makeBundleTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let repoURL = root.appendingPathComponent("custom-hb-repo", isDirectory: true)
        let paths = AppPaths.isolated(root: root, environment: ["HOMEBREW_REPOSITORY": repoURL.path])
        let report = HomebrewWritePermissionReport.probe(paths: paths) { url in
            url.path != repoURL.deletingLastPathComponent().path && url.path != repoURL.path
        }
        #expect(report.canManagePackages == true)
        #expect(report.canUpdateRepository == false)
        #expect(report.repositoryPath == repoURL.path)

        let err = RackError.ioError(path: "/Applications/Foo.app", detail: "Operation not permitted (EPERM)")
        #expect(err.localizedRecoverySuggestion(locale: Locale(identifier: "en")).contains("App Management"))
        #expect(err.localizedRecoverySuggestion(locale: Locale(identifier: "zh-Hans")).contains("App 管理"))
        #expect(err.localizedRecoverySuggestion(locale: Locale(identifier: "zh-Hant")).contains("App 管理"))

        #expect(
            BrewService.mutationArguments(
                action: .install, kind: .cask, target: "ghostty", dryRun: false, adoptExistingApp: true
            ) == ["install", "--cask", "--adopt", "ghostty"]
        )
        #expect(
            BrewService.mutationArguments(
                action: .install, kind: .cask, target: "ghostty", dryRun: true, adoptExistingApp: true
            ) == ["install", "--dry-run", "--cask", "--adopt", "ghostty"]
        )
        #expect(
            BrewService.mutationArguments(
                action: .install, kind: .formula, target: "jq", dryRun: false, adoptExistingApp: true
            ) == ["install", "jq"]
        )
    }

    @Test(
        "ConfigSnapshotStore lists newest-first snapshots, diffs, restores atomically with zsh -n, and rejects symlinks"
    )
    func configSnapshotRollbackAndGuards() async throws {
        let (root, paths) = try makeBundleTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<22 {
            _ = try ConfigSnapshotStore.saveSnapshot(
                contents: Data("export FOO=v\(i)\n".utf8),
                filename: "shell.zsh",
                inBackupsDir: paths.backupsDirURL,
                now: baseDate.addingTimeInterval(TimeInterval(i * 60)),
                maxSnapshots: 20
            )
        }
        let listed = ConfigSnapshotStore.listSnapshots(inBackupsDir: paths.backupsDirURL)
        #expect(listed.count == 20)
        #expect(listed[0].timestamp > listed[1].timestamp)

        // Write live shell.zsh with different content and preview diff.
        try FileManager.default.createDirectory(at: paths.managedShellDirURL, withIntermediateDirectories: true)
        try Data("export FOO=live\n".utf8).write(to: paths.managedShellFileURL)
        let preview = try ConfigSnapshotStore.previewDiff(
            snapshotFileURL: listed[0].fileURL, liveURL: paths.managedShellFileURL
        )
        #expect(preview.hasChanges == true)
        #expect(preview.unifiedDiff.contains("-export FOO=live"))
        #expect(preview.unifiedDiff.contains("+export FOO=v21"))

        let runner = StructuredPipeRunner(processRole: .gui, paths: paths)
        let backupURL = try await ConfigSnapshotStore.restoreSnapshot(
            listed[0], to: paths.managedShellFileURL, paths: paths, commandRunner: runner,
            now: baseDate.addingTimeInterval(3_600)
        )
        #expect(backupURL != nil)
        #expect(try String(contentsOf: paths.managedShellFileURL, encoding: .utf8) == "export FOO=v21\n")

        // Broken Zsh syntax snapshot must fail `/bin/zsh -n` without overwriting live file.
        let badSnapURL = try ConfigSnapshotStore.saveSnapshot(
            contents: Data("if [ broken\n".utf8),
            filename: "shell.zsh",
            inBackupsDir: paths.backupsDirURL,
            now: baseDate.addingTimeInterval(7_200)
        )
        let badSnap = ConfigSnapshotFile(
            timestamp: "bad", fileName: "shell.zsh", fileURL: badSnapURL, sizeBytes: 12
        )
        await #expect(throws: RackError.self) {
            _ = try await ConfigSnapshotStore.restoreSnapshot(
                badSnap, to: paths.managedShellFileURL, paths: paths, commandRunner: runner
            )
        }
        #expect(try String(contentsOf: paths.managedShellFileURL, encoding: .utf8) == "export FOO=v21\n")

        // Symlinked live file hard-rejects rollback.
        let outside = root.appendingPathComponent("outside.zsh")
        try Data("export X=1\n".utf8).write(to: outside)
        try FileManager.default.removeItem(at: paths.managedShellFileURL)
        try FileManager.default.createSymbolicLink(
            atPath: paths.managedShellFileURL.path, withDestinationPath: outside.path
        )
        await #expect(throws: RackError.self) {
            _ = try await ConfigSnapshotStore.restoreSnapshot(
                listed[0], to: paths.managedShellFileURL, paths: paths, commandRunner: runner
            )
        }
    }
}

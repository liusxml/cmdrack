import Foundation
import Synchronization
import Testing

@testable import RackCore

private final class SessionMockRunner: CommandRunning, Sendable {
    let recordedSpecs = Mutex<[CommandSpec]>([])
    let jsonPayload: String

    init(jsonPayload: String) {
        self.jsonPayload = jsonPayload
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        recordedSpecs.withLock { $0.append(spec) }
        return CommandOutput(exitCode: 0, stdout: Data(jsonPayload.utf8), stderr: Data(), durationMS: 4)
    }

    var specs: [CommandSpec] {
        recordedSpecs.withLock { $0 }
    }
}

private func makeSessionTestContext(
    trustPlugin: Bool = true
) throws -> (root: URL, paths: AppPaths, verifier: VfoxProvenanceVerifier) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-pty-sess-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    let pluginDir = paths.vfoxPluginsDirURL.appendingPathComponent("java", isDirectory: true)
    try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
    try Data("PLUGIN = { name = 'java' }\n".utf8).write(
        to: pluginDir.appendingPathComponent("metadata.lua", isDirectory: false)
    )
    let store = FileVfoxProvenanceStore(
        storageURL: paths.cachesDirURL.appendingPathComponent("provenance.json", isDirectory: false)
    )
    let verifier = VfoxProvenanceVerifier(paths: paths, store: store)
    if trustPlugin {
        _ = try verifier.trustInstalledPlugin(plugin: "java", sourceKind: .official, pluginDirectory: pluginDir)
    }
    return (root, paths, verifier)
}

@Suite("VfoxTerminalSessionBuilder")
struct VfoxTerminalSessionBuilderTests {
    @Test("Builds 0o700 session dir with session.lock, transient .vfox.toml, and dual-file bootstrap")
    func buildsExplicitSDKSessionAndProtectsLock() async throws {
        let (root, paths, verifier) = try makeSessionTestContext(trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let envJSON = """
            {
              "is_hook_env": true,
              "paths": ["/opt/test-jdk-21/bin"],
              "sdks": { "java": { "version": "21.0.2", "JAVA_HOME": "/opt/test-jdk-21" } }
            }
            """
        let runner = SessionMockRunner(jsonPayload: envJSON)
        let builder = VfoxTerminalSessionBuilder(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let prepared = try await builder.buildSession(
            target: .explicitSDK(plugin: "java", version: "21.0.2", projectDirectory: nil),
            baseEnvironment: ["HOME": paths.homeDirectoryURL.path, "ZDOTDIR": "/tmp/custom-zdot", "__VFOX_PID": "999"]
        )

        // Verify 0o700 session dir, 0o600 bootstrap & transient .vfox.toml, and zero `/bin/zsh -c`.
        let sessionDir = prepared.spec.sessionDirectoryURL
        #expect(UnsafeDarwinBridge.inspectPath(sessionDir.path).permissions == 0o700)
        #expect(UnsafeDarwinBridge.inspectPath(sessionDir.appendingPathComponent(".zshenv").path).permissions == 0o600)
        #expect(UnsafeDarwinBridge.inspectPath(sessionDir.appendingPathComponent(".zshrc").path).permissions == 0o600)
        let tomlURL = sessionDir.appendingPathComponent(".vfox.toml")
        #expect(UnsafeDarwinBridge.inspectPath(tomlURL.path).permissions == 0o600)
        let tomlText = try String(contentsOf: tomlURL, encoding: .utf8)
        #expect(tomlText == "[tools]\n\"java\" = \"21.0.2\"\n")
        #expect(prepared.spec.executablePath == "/bin/zsh")
        #expect(prepared.spec.arguments == ["-i"])
        #expect(prepared.spec.environmentAdditions["ZDOTDIR"] == sessionDir.path)
        #expect(prepared.spec.environmentAdditions["__CMDRACK_ORIG_ZDOTDIR"] == "/tmp/custom-zdot")
        #expect(prepared.spec.environmentAdditions["__CMDRACK_ORIG_ZDOTDIR_SET"] == "1")
        #expect(prepared.spec.environmentRemovals.contains("__VFOX_PID"))
        #expect(runner.specs.first?.workingDirectory == sessionDir.path)

        // StartupJanitorUseCase MUST skip live locked session dir, then purge after lock release.
        let janitor = StartupJanitorUseCase(paths: paths, staleTempAgeSeconds: 0)
        let liveReport = try janitor.run(isIdle: true)
        #expect(liveReport.skippedLiveSessionDirs == 1)
        #expect(liveReport.purgedSessionDirs == 0)

        prepared.lock.release(removeSessionDirectory: false)
        let staleReport = try janitor.run(isIdle: true)
        #expect(staleReport.purgedSessionDirs == 1)
        #expect(!FileManager.default.fileExists(atPath: sessionDir.path))
    }

    @Test("Blocks untrusted plugin before writing .vfox.toml or running vfox env --json and cleans dir")
    func blocksUntrustedPluginAndCleansSessionDir() async throws {
        let (root, paths, verifier) = try makeSessionTestContext(trustPlugin: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = SessionMockRunner(jsonPayload: "{}")
        let builder = VfoxTerminalSessionBuilder(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        await #expect(throws: RackError.self) {
            _ = try await builder.buildSession(
                target: .explicitSDK(plugin: "java", version: "21.0.2", projectDirectory: nil),
                baseEnvironment: ["HOME": paths.homeDirectoryURL.path]
            )
        }
        #expect(runner.specs.isEmpty)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: paths.ptySessionsDirURL.path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test("Rejects missing or symlinked project directory target")
    func rejectsMissingAndSymlinkedProjectDir() async throws {
        let (root, paths, verifier) = try makeSessionTestContext(trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = SessionMockRunner(jsonPayload: "{}")
        let builder = VfoxTerminalSessionBuilder(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        await #expect(throws: RackError.self) {
            _ = try await builder.buildSession(target: .projectDirectory(missing))
        }

        let realDir = root.appendingPathComponent("real-project", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let linkDir = root.appendingPathComponent("link-project", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: linkDir.path, withDestinationPath: realDir.path)
        await #expect(throws: RackError.self) {
            _ = try await builder.buildSession(target: .projectDirectory(linkDir))
        }
    }

    @Test("Real interactive Zsh preserves ~/.zshenv XDG ZDOTDIR and prevents _vfox_hook precmd overwrite")
    func realInteractiveZshPreservesXDGAndLocksEnv() async throws {
        let (root, paths, verifier) = try makeSessionTestContext(trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let homeDir = paths.homeDirectoryURL
        let xdgZdotdir = homeDir.appendingPathComponent(".config/zsh", isDirectory: true)
        try FileManager.default.createDirectory(at: xdgZdotdir, withIntermediateDirectories: true)

        // User ~/.zshenv exports XDG ZDOTDIR (typical XDG setup with no GUI ZDOTDIR set).
        try Data("export ZDOTDIR=\"$HOME/.config/zsh\"\n".utf8).write(
            to: homeDir.appendingPathComponent(".zshenv", isDirectory: false)
        )

        // User XDG .zshrc sets a marker, injects a stale __VFOX_CURTMPPATH, and installs _vfox_hook
        // in both precmd_functions and chpwd_functions attempting to clobber JAVA_HOME and PATH.
        let userZshrc = """
            export MY_USER_MARKER=kept_from_xdg_zshrc
            export __VFOX_CURTMPPATH=/tmp/stale-vfox-hook
            path=("/tmp/stale-vfox-hook/bin" "${path[@]}")
            export PATH
            _vfox_hook() {
              export JAVA_HOME=/wrong/jdk
              path=("/wrong/bin" "${path[@]}")
              export PATH
            }
            precmd_functions+=(_vfox_hook)
            chpwd_functions+=(_vfox_hook)
            """
        try Data(userZshrc.utf8).write(to: xdgZdotdir.appendingPathComponent(".zshrc", isDirectory: false))

        let lockedJDK = "/expected/locked/jdk"
        let lockedBin = "/expected/locked/jdk/bin"
        let envJSON = """
            {
              "is_hook_env": true,
              "paths": ["\(lockedBin)"],
              "sdks": { "java": { "version": "21.0.2", "JAVA_HOME": "\(lockedJDK)" } }
            }
            """
        let runner = SessionMockRunner(jsonPayload: envJSON)
        let builder = VfoxTerminalSessionBuilder(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let prepared = try await builder.buildSession(
            target: .explicitSDK(plugin: "java", version: "21.0.2", projectDirectory: homeDir),
            baseEnvironment: ["HOME": homeDir.path, "PATH": "/usr/bin:/bin"]
        )
        defer { prepared.lock.release(removeSessionDirectory: true) }

        // Spawn real `/bin/zsh -i` inside a PTY via python3 `pty.openpty()` (no `/bin/zsh -c`).
        let probeScript = """
            import os, pty, select, subprocess, time
            master, slave = pty.openpty()
            env = {
                "HOME": os.environ["CMDRACK_TEST_HOME"],
                "PATH": "/usr/bin:/bin",
                "ZDOTDIR": os.environ["CMDRACK_TEST_ZDOTDIR"],
                "__CMDRACK_ORIG_ZDOTDIR_SET": "0",
                "TERM": "xterm-256color",
            }
            proc = subprocess.Popen(
                ["/bin/zsh", "-i"],
                stdin=slave, stdout=slave, stderr=slave,
                env=env, close_fds=True, start_new_session=True,
            )
            os.close(slave)
            time.sleep(0.35)
            cmd = (
                'for fn in $precmd_functions; do $fn; done\\n'
                'print "R_ZDOTDIR=$ZDOTDIR"\\n'
                'print "R_MARKER=$MY_USER_MARKER"\\n'
                'print "R_JAVA_HOME=$JAVA_HOME"\\n'
                'print "R_PATH=$PATH"\\n'
                'print "R_HOOK=${(j:,:)precmd_functions}|${(j:,:)chpwd_functions}|$(whence -w _vfox_hook 2>/dev/null)"\\n'
                'exit 0\\n'
            )
            os.write(master, cmd.encode())
            chunks = []
            deadline = time.time() + 5.0
            while time.time() < deadline:
                r, _, _ = select.select([master], [], [], 0.2)
                if r:
                    try:
                        data = os.read(master, 8192)
                    except OSError:
                        break
                    if not data:
                        break
                    chunks.append(data)
                elif proc.poll() is not None:
                    break
            proc.wait(timeout=3.0)
            os.close(master)
            print(b"".join(chunks).decode("utf-8", errors="replace"))
            """

        let spec = CommandSpec(
            executablePath: "/usr/bin/python3",
            arguments: ["-c", probeScript],
            environmentAdditions: [
                "CMDRACK_TEST_HOME": homeDir.path,
                "CMDRACK_TEST_ZDOTDIR": prepared.spec.zdotdirURL.path,
            ],
            workingDirectory: homeDir.path,
            timeout: .seconds(15)
        )
        let output = try await StructuredPipeRunner(processRole: .gui, paths: paths).run(spec)
        let transcript = output.stdoutString

        #expect(transcript.contains("R_ZDOTDIR=\(xdgZdotdir.path)"))
        #expect(transcript.contains("R_MARKER=kept_from_xdg_zshrc"))
        #expect(transcript.contains("R_JAVA_HOME=\(lockedJDK)"))
        #expect(!transcript.contains("R_JAVA_HOME=/wrong/jdk"))
        #expect(transcript.contains("R_PATH=\(lockedBin):"))
        #expect(!transcript.contains("/tmp/stale-vfox-hook"))
        #expect(!transcript.contains("_vfox_hook: function"))
        #expect(!transcript.contains("R_HOOK=_vfox_hook"))
    }

    @Test("Rejects symlinked appSupportDirURL, unsets internal vfox keys, and clears EXIT cleanup trap")
    func checksAppSupportSymlinkUnsetsInternalKeysAndClearsExitTrap() async throws {
        let (root, paths, verifier) = try makeSessionTestContext(trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let envJSON = """
            {
              "is_hook_env": true,
              "paths": ["/opt/test-jdk-21/bin"],
              "sdks": { "java": { "version": "21.0.2", "JAVA_HOME": "/opt/test-jdk-21" } }
            }
            """
        let runner = SessionMockRunner(jsonPayload: envJSON)
        let builder = VfoxTerminalSessionBuilder(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let prepared = try await builder.buildSession(
            target: .explicitSDK(plugin: "java", version: "21.0.2", projectDirectory: nil),
            baseEnvironment: [
                "HOME": paths.homeDirectoryURL.path,
                "__VFOX_ORIG_PATH": "/orig",
                "__VFOX_INITIALIZED": "1",
                "__VFOX_EXEC_VERSIONS": "java=21",
            ]
        )
        defer { prepared.lock.release(removeSessionDirectory: true) }

        #expect(prepared.spec.environmentRemovals.contains("__VFOX_ORIG_PATH"))
        #expect(prepared.spec.environmentRemovals.contains("__VFOX_INITIALIZED"))
        #expect(prepared.spec.environmentRemovals.contains("__VFOX_EXEC_VERSIONS"))
        let zshrc = try String(contentsOf: prepared.spec.zdotdirURL.appendingPathComponent(".zshrc"), encoding: .utf8)
        #expect(zshrc.contains("trap - EXIT 2>/dev/null || true"))
        #expect(
            zshrc.contains(
                "unset __VFOX_CURTMPPATH __VFOX_PID __VFOX_SHELL __VFOX_ORIG_PATH __VFOX_INITIALIZED __VFOX_EXEC_VERSIONS"
            )
        )

        // Real zsh verifies user `.zshrc` EXIT trap (e.g., vfox env --cleanup) does not fire on exit.
        let homeDir = paths.homeDirectoryURL
        try Data("trap 'print R_TRAP_FIRED' EXIT\n".utf8).write(
            to: homeDir.appendingPathComponent(".zshrc", isDirectory: false)
        )
        let trapScript = """
            import os, pty, select, subprocess, time
            master, slave = pty.openpty()
            env = {
                "HOME": os.environ["CMDRACK_TEST_HOME"],
                "PATH": "/usr/bin:/bin",
                "ZDOTDIR": os.environ["CMDRACK_TEST_ZDOTDIR"],
                "__CMDRACK_ORIG_ZDOTDIR_SET": "0",
                "TERM": "xterm-256color",
            }
            proc = subprocess.Popen(
                ["/bin/zsh", "-i"],
                stdin=slave, stdout=slave, stderr=slave,
                env=env, close_fds=True, start_new_session=True,
            )
            os.close(slave)
            time.sleep(0.25)
            os.write(master, b'print "R_DONE"\\nexit 0\\n')
            chunks = []
            deadline = time.time() + 5.0
            while time.time() < deadline:
                r, _, _ = select.select([master], [], [], 0.2)
                if r:
                    try:
                        data = os.read(master, 8192)
                    except OSError:
                        break
                    if not data:
                        break
                    chunks.append(data)
                elif proc.poll() is not None:
                    break
            proc.wait(timeout=3.0)
            os.close(master)
            print(b"".join(chunks).decode("utf-8", errors="replace"))
            """
        let output = try await StructuredPipeRunner(processRole: .gui, paths: paths).run(
            CommandSpec(
                executablePath: "/usr/bin/python3",
                arguments: ["-c", trapScript],
                environmentAdditions: [
                    "CMDRACK_TEST_HOME": homeDir.path,
                    "CMDRACK_TEST_ZDOTDIR": prepared.spec.zdotdirURL.path,
                ],
                workingDirectory: homeDir.path,
                timeout: .seconds(15)
            )
        )
        #expect(output.stdoutString.contains("R_DONE"))
        #expect(!output.stdoutString.contains("R_TRAP_FIRED"))

        // Symlinked appSupportDirURL (parent of ptySessionsDirURL) MUST fail closed.
        let badHome = root.appendingPathComponent("sym-appsupport-home", isDirectory: true)
        let badPaths = AppPaths.isolated(root: badHome)
        let extDir = root.appendingPathComponent("ext-appsupport", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: badPaths.appSupportDirURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: badPaths.appSupportDirURL, withDestinationURL: extDir)
        let badBuilder = VfoxTerminalSessionBuilder(
            paths: badPaths, provenanceVerifier: verifier, commandRunner: runner
        )
        do throws(RackError) {
            _ = try await badBuilder.buildSession(
                target: .explicitSDK(plugin: "java", version: "21.0.2", projectDirectory: nil)
            )
            Issue.record("Expected configSymlinkDetected for symlinked appSupportDirURL")
        } catch {
            if case .configSymlinkDetected = error {
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }
}

import Foundation
import Synchronization
import Testing

@testable import RackCore

private final class EnvMockCommandRunner: CommandRunning, Sendable {
    let recordedSpecs = Mutex<[CommandSpec]>([])
    let handler: @Sendable (CommandSpec) throws(RackError) -> CommandOutput

    init(handler: @escaping @Sendable (CommandSpec) throws(RackError) -> CommandOutput) {
        self.handler = handler
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        recordedSpecs.withLock { $0.append(spec) }
        return try handler(spec)
    }

    var specs: [CommandSpec] {
        recordedSpecs.withLock { $0 }
    }
}

private func makeEnvInspectorTestContext(
    pluginName: String = "java",
    trustPlugin: Bool = true
) throws -> (root: URL, paths: AppPaths, verifier: VfoxProvenanceVerifier, pluginDir: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-vfox-env-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    let pluginDir = paths.vfoxPluginsDirURL.appendingPathComponent(pluginName, isDirectory: true)
    try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
    try Data("PLUGIN = { name = '\(pluginName)' }\n".utf8).write(
        to: pluginDir.appendingPathComponent("metadata.lua", isDirectory: false)
    )
    let store = FileVfoxProvenanceStore(
        storageURL: paths.cachesDirURL.appendingPathComponent("provenance.json", isDirectory: false)
    )
    let verifier = VfoxProvenanceVerifier(paths: paths, store: store)
    if trustPlugin {
        _ = try verifier.trustInstalledPlugin(plugin: pluginName, sourceKind: .official, pluginDirectory: pluginDir)
    }
    return (root, paths, verifier, pluginDir)
}

@Suite("VfoxEnvInspector")
struct VfoxEnvInspectorTests {
    @Test("Fail-closed blocks untrusted and tampered plugins across env --json, include-path, and lib-path")
    func failClosedAcrossAllEntrypoints() async throws {
        let (root, paths, verifier, pluginDir) = try makeEnvInspectorTestContext(pluginName: "java", trustPlugin: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = EnvMockCommandRunner { _ in
            Issue.record("Untrusted plugin must never invoke vfox subprocess")
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 0)
        }
        let inspector = VfoxEnvInspector(paths: paths, provenanceVerifier: verifier, commandRunner: runner)

        await #expect(throws: RackError.self) {
            _ = try await inspector.inspect(plugin: "java", version: "21.0.2", full: true)
        }
        await #expect(throws: RackError.self) {
            _ = try await inspector.inspectEnvJSON(plugin: "java", full: false)
        }
        await #expect(throws: RackError.self) {
            _ = try await inspector.inspectEnvJSON(plugin: nil, full: false)
        }
        await #expect(throws: RackError.self) {
            _ = try await inspector.inspectIncludePaths(plugin: "java", version: "21.0.2")
        }
        await #expect(throws: RackError.self) {
            _ = try await inspector.inspectLibraryPaths(plugin: "java", version: "21.0.2")
        }
        #expect(runner.specs.isEmpty)

        // Trust then tamper metadata.lua -> must still reject with zero subprocess calls.
        _ = try verifier.trustInstalledPlugin(plugin: "java", sourceKind: .official, pluginDirectory: pluginDir)
        try Data("PLUGIN = { name = 'tampered' }\n".utf8).write(
            to: pluginDir.appendingPathComponent("metadata.lua", isDirectory: false)
        )
        await #expect(throws: RackError.self) {
            _ = try await inspector.inspect(plugin: "java")
        }
        #expect(runner.specs.isEmpty)
    }

    @Test("Parses env --json [--full], include-path, lib-path and formats CPATH/LIBRARY_PATH snippets")
    func parsesValidEnvAndCompilerPaths() async throws {
        let (root, paths, verifier, _) = try makeEnvInspectorTestContext(pluginName: "java", trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let envPayload = """
            {
              "is_hook_env": true,
              "paths": ["/opt/jdk/Contents/Home/bin", "/opt/jdk/Contents/Home/bin"],
              "env": { "GLOBAL_FLAG": "1", "BAD-KEY": "skip" },
              "env_keys": [{ "key": "TOP_KEY", "value": "abc" }],
              "sdks": {
                "java": {
                  "version": "21.0.2",
                  "JAVA_HOME": "/opt/jdk/Contents/Home",
                  "PATH": "/opt/jdk/extra/bin:/opt/jdk/Contents/Home/bin",
                  "env_keys": [{ "key": "JDK_RELEASE", "value": "21" }]
                },
                "nodejs": "22.14.0"
              }
            }
            """
        let runner = EnvMockCommandRunner { spec in
            if spec.arguments.first == "env" {
                return CommandOutput(exitCode: 0, stdout: Data(envPayload.utf8), stderr: Data(), durationMS: 5)
            }
            if spec.arguments.first == "include-path" {
                let text = "\u{1B}[32m/opt/jdk/include:/opt/jdk/include/darwin\u{1B}[0m\n"
                return CommandOutput(exitCode: 0, stdout: Data(text.utf8), stderr: Data(), durationMS: 3)
            }
            if spec.arguments.first == "lib-path" {
                let text = "/opt/jdk/lib\n/opt/jdk/lib/server\n"
                return CommandOutput(exitCode: 0, stdout: Data(text.utf8), stderr: Data(), durationMS: 3)
            }
            return CommandOutput(exitCode: 1, stdout: Data(), stderr: Data(), durationMS: 1)
        }

        let inspector = VfoxEnvInspector(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let snapshot = try await inspector.inspect(plugin: "java", version: "21.0.2", full: true)

        #expect(runner.specs.count == 3)
        #expect(runner.specs[0].arguments == ["env", "--json", "--full"])
        #expect(runner.specs[1].arguments == ["include-path", "java@21.0.2"])
        #expect(runner.specs[2].arguments == ["lib-path", "java@21.0.2"])
        #expect(runner.specs[0].environmentRemovals.contains("__VFOX_CURTMPPATH"))

        #expect(snapshot.isHookEnv == true)
        #expect(snapshot.pathEntries == ["/opt/jdk/Contents/Home/bin", "/opt/jdk/extra/bin"])
        #expect(snapshot.envVars["JAVA_HOME"] == "/opt/jdk/Contents/Home")
        #expect(snapshot.envVars["GLOBAL_FLAG"] == "1")
        #expect(snapshot.envVars["TOP_KEY"] == "abc")
        #expect(snapshot.envVars["JDK_RELEASE"] == "21")
        #expect(snapshot.envVars["BAD-KEY"] == nil)
        #expect(snapshot.activeSDKs == ["java": "21.0.2", "nodejs": "22.14.0"])
        #expect(snapshot.includePaths == ["/opt/jdk/include", "/opt/jdk/include/darwin"])
        #expect(snapshot.libraryPaths == ["/opt/jdk/lib", "/opt/jdk/lib/server"])
        #expect(snapshot.cpathExportSnippet == "export CPATH='/opt/jdk/include:/opt/jdk/include/darwin'")
        #expect(snapshot.libraryPathExportSnippet == "export LIBRARY_PATH='/opt/jdk/lib:/opt/jdk/lib/server'")

        // Standalone include-path / lib-path with exit 1 gracefully return empty array.
        let emptyRunner = EnvMockCommandRunner { _ in
            CommandOutput(exitCode: 1, stdout: Data(), stderr: Data("not supported".utf8), durationMS: 1)
        }
        let emptyInspector = VfoxEnvInspector(paths: paths, provenanceVerifier: verifier, commandRunner: emptyRunner)
        #expect(try await emptyInspector.inspectIncludePaths(plugin: "java").isEmpty)
        #expect(try await emptyInspector.inspectLibraryPaths(plugin: "java").isEmpty)
        #expect(VfoxEnvSnapshot().cpathExportSnippet.isEmpty)
        #expect(VfoxEnvSnapshot().libraryPathExportSnippet.isEmpty)
    }

    @Test("Handles empty and invalid JSON cleanly")
    func handlesEmptyAndInvalidJSON() throws {
        #expect(try VfoxEnvInspector.parseEnvJSON(Data()) == VfoxEnvSnapshot())
        #expect(throws: RackError.self) {
            _ = try VfoxEnvInspector.parseEnvJSON(Data("not json".utf8))
        }
        #expect(throws: RackError.self) {
            _ = try VfoxEnvInspector.parseEnvJSON(Data("[1,2,3]".utf8))
        }
        #expect(VfoxEnvInspector.isSafePOSIXEnvKey("JAVA_HOME_21") == true)
        #expect(VfoxEnvInspector.isSafePOSIXEnvKey("1ABC") == false)
        #expect(VfoxEnvInspector.isSafePOSIXEnvKey("BAD-KEY") == false)
        #expect(VfoxEnvInspector.isSafePOSIXEnvKey("") == false)
    }

    @Test(
        "Evaluates versioned inspect in 0o700 transient .vfox.toml dir, cleans up, strips internal keys, and routes PATH"
    )
    func versionedTransientTomlCleanupAndEnvNormalization() async throws {
        let (root, paths, verifier, _) = try makeEnvInspectorTestContext(pluginName: "java", trustPlugin: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capturedDir = Mutex<URL?>(nil)
        let capturedTOML = Mutex<String?>(nil)
        let capturedDirPerms = Mutex<UInt16?>(nil)
        let capturedTOMLPerms = Mutex<UInt16?>(nil)

        let runner = EnvMockCommandRunner { spec in
            if spec.arguments.first == "env", let workDir = spec.workingDirectory {
                let cwd = URL(fileURLWithPath: workDir, isDirectory: true)
                capturedDir.withLock { $0 = cwd }
                capturedDirPerms.withLock { $0 = UnsafeDarwinBridge.inspectPath(cwd.path).permissions }
                let tomlURL = cwd.appendingPathComponent(".vfox.toml", isDirectory: false)
                capturedTOMLPerms.withLock { $0 = UnsafeDarwinBridge.inspectPath(tomlURL.path).permissions }
                capturedTOML.withLock { $0 = try? String(contentsOf: tomlURL, encoding: .utf8) }
                #expect(spec.environmentRemovals.contains("__VFOX_ORIG_PATH"))
                #expect(spec.environmentRemovals.contains("__VFOX_INITIALIZED"))
                #expect(spec.environmentRemovals.contains("__VFOX_EXEC_VERSIONS"))
                let json = """
                    {
                      "env": {
                        "PATH": "/from/env/bin:/from/env/sbin",
                        "__VFOX_ORIG_PATH": "/orig",
                        "__VFOX_INITIALIZED": "1",
                        "__VFOX_EXEC_VERSIONS": "java=21.0.2"
                      },
                      "env_vars": { "PATH": "/from/env-vars/bin", "KEEP_ME": "yes" },
                      "env_keys": [
                        { "key": "PATH", "value": "/from/env-keys/bin" },
                        { "key": "__VFOX_ORIG_PATH", "value": "/nope" }
                      ]
                    }
                    """
                return CommandOutput(exitCode: 0, stdout: Data(json.utf8), stderr: Data(), durationMS: 3)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 2)
        }

        let inspector = VfoxEnvInspector(paths: paths, provenanceVerifier: verifier, commandRunner: runner)
        let snapshot = try await inspector.inspect(plugin: "java", version: "21.0.2", full: false)

        let dirURL = try #require(capturedDir.withLock { $0 })
        #expect(capturedDirPerms.withLock { $0 } == 0o700)
        #expect(capturedTOMLPerms.withLock { $0 } == 0o600)
        #expect(capturedTOML.withLock { $0 } == "[tools]\n\"java\" = \"21.0.2\"\n")
        #expect(!FileManager.default.fileExists(atPath: dirURL.path))
        #expect(
            snapshot.pathEntries == [
                "/from/env/bin", "/from/env/sbin", "/from/env-vars/bin", "/from/env-keys/bin",
            ]
        )
        #expect(snapshot.envVars["PATH"] == nil)
        #expect(snapshot.envVars["__VFOX_ORIG_PATH"] == nil)
        #expect(snapshot.envVars["__VFOX_INITIALIZED"] == nil)
        #expect(snapshot.envVars["__VFOX_EXEC_VERSIONS"] == nil)
        #expect(snapshot.envVars["KEEP_ME"] == "yes")

        // Cleanup still runs when vfox env --json throws.
        let failingDir = Mutex<URL?>(nil)
        let failingRunner = EnvMockCommandRunner { spec throws(RackError) in
            if let workDir = spec.workingDirectory {
                failingDir.withLock { $0 = URL(fileURLWithPath: workDir, isDirectory: true) }
            }
            throw .commandFailed(command: "vfox env", exitCode: 1, stderrSummary: "boom")
        }
        let failingInspector = VfoxEnvInspector(
            paths: paths, provenanceVerifier: verifier, commandRunner: failingRunner
        )
        await #expect(throws: RackError.self) {
            _ = try await failingInspector.inspect(plugin: "java", version: "21.0.2")
        }
        let failedDirURL = try #require(failingDir.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: failedDirURL.path))

        // Untrusted sibling plugin blocks inspect(plugin: "java") and inspectEnvJSON(plugin: "java").
        let evilDir = paths.vfoxPluginsDirURL.appendingPathComponent("evil", isDirectory: true)
        try FileManager.default.createDirectory(at: evilDir, withIntermediateDirectories: true)
        try Data("PLUGIN = { name = 'evil' }\n".utf8).write(to: evilDir.appendingPathComponent("metadata.lua"))
        let zeroRunner = EnvMockCommandRunner { _ in
            Issue.record("Untrusted sibling plugin must block env --json")
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 0)
        }
        let blockedInspector = VfoxEnvInspector(paths: paths, provenanceVerifier: verifier, commandRunner: zeroRunner)
        await #expect(throws: RackError.self) { _ = try await blockedInspector.inspect(plugin: "java") }
        await #expect(throws: RackError.self) { _ = try await blockedInspector.inspectEnvJSON(plugin: "java") }
        #expect(zeroRunner.specs.isEmpty)
    }
}

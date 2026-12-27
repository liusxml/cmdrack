import Darwin
public import Foundation
import Synchronization
import System

public enum VfoxTerminalSessionTarget: Sendable, Equatable {
    case projectDirectory(URL)
    case explicitSDK(plugin: String, version: String, projectDirectory: URL?)
}

public struct VfoxTerminalSessionSpec: Sendable, Equatable {
    public let sessionID: UUID
    public let title: String
    public let sessionDirectoryURL: URL
    public let lockFileURL: URL
    public let zdotdirURL: URL
    public let workingDirectoryURL: URL
    public let executablePath: String
    public let arguments: [String]
    public let environmentAdditions: [String: String]
    public let environmentRemovals: Set<String>
    public let evaluatedEnv: VfoxEnvSnapshot

    public init(
        sessionID: UUID, title: String, sessionDirectoryURL: URL, lockFileURL: URL, zdotdirURL: URL,
        workingDirectoryURL: URL, executablePath: String, arguments: [String],
        environmentAdditions: [String: String], environmentRemovals: Set<String>, evaluatedEnv: VfoxEnvSnapshot
    ) {
        (self.sessionID, self.title, self.sessionDirectoryURL) = (sessionID, title, sessionDirectoryURL)
        (self.lockFileURL, self.zdotdirURL, self.workingDirectoryURL) = (lockFileURL, zdotdirURL, workingDirectoryURL)
        (self.executablePath, self.arguments) = (executablePath, arguments)
        (self.environmentAdditions, self.environmentRemovals) = (environmentAdditions, environmentRemovals)
        self.evaluatedEnv = evaluatedEnv
    }
}

/// Holds the `O_EXLOCK | O_CLOEXEC` file descriptor for an active PTY session directory so
/// `StartupJanitorUseCase` skips live sessions and reclaims orphaned directories after crashes.
public final class VfoxSessionLock: Sendable {
    public let lockFileURL: URL
    public let sessionDirectoryURL: URL
    private let fdBox: Mutex<Int32?>

    init(fileDescriptor: FileDescriptor, lockFileURL: URL, sessionDirectoryURL: URL) {
        self.lockFileURL = lockFileURL
        self.sessionDirectoryURL = sessionDirectoryURL
        self.fdBox = Mutex(fileDescriptor.rawValue)
    }

    public func release(removeSessionDirectory: Bool = false) {
        let fd = fdBox.withLock { current -> Int32? in
            let existing = current
            current = nil
            return existing
        }
        if let fd {
            try? FileDescriptor(rawValue: fd).close()
        }
        if removeSessionDirectory {
            try? FileManager.default.removeItem(at: sessionDirectoryURL)
        }
    }

    deinit {
        release(removeSessionDirectory: false)
    }
}

public struct PreparedVfoxTerminalSession: Sendable {
    public let spec: VfoxTerminalSessionSpec
    public let lock: VfoxSessionLock

    public init(spec: VfoxTerminalSessionSpec, lock: VfoxSessionLock) {
        self.spec = spec
        self.lock = lock
    }
}

/// Headless builder for isolated multi-tab interactive Zsh sessions (`Lane C`).
///
/// Generates a `0o700` session directory under `paths.ptySessionsDirURL/<uuid>` containing:
/// - `session.lock` (`O_EXLOCK | O_CLOEXEC`), protecting live tabs from `StartupJanitorUseCase`;
/// - optional transient `.vfox.toml` for unbound `<sdk>@<ver>` evaluation via `vfox env --json`;
/// - dual-file `ZDOTDIR` bootstrap (`.zshenv` + `.zshrc`) that preserves XDG `ZDOTDIR` exported
///   by `~/.zshenv`, removes `_vfox_hook` from both `precmd_functions` and `chpwd_functions`,
///   strips `$__VFOX_CURTMPPATH` entries from `PATH`, and locks the evaluated SDK environment.
public struct VfoxTerminalSessionBuilder: Sendable {
    private static let excludedEnvKeys: Set<String> = ["PATH", "ZDOTDIR"]

    public let paths: AppPaths
    public let provenanceVerifier: VfoxProvenanceVerifier
    public let envInspector: VfoxEnvInspector

    public init(
        paths: AppPaths,
        provenanceVerifier: VfoxProvenanceVerifier,
        commandRunner: any CommandRunning,
        processRole: ProcessRole = .gui
    ) {
        self.paths = paths
        self.provenanceVerifier = provenanceVerifier
        self.envInspector = VfoxEnvInspector(
            paths: paths,
            provenanceVerifier: provenanceVerifier,
            commandRunner: commandRunner,
            processRole: processRole
        )
    }

    public func buildSession(
        target: VfoxTerminalSessionTarget,
        title: String? = nil,
        sessionID: UUID = UUID(),
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws(RackError) -> PreparedVfoxTerminalSession {
        let sessionDir = paths.ptySessionsDirURL
            .appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
        let lockURL = sessionDir.appendingPathComponent("session.lock", isDirectory: false)

        let lock = try createSessionDirectoryAndLock(sessionDir: sessionDir, lockURL: lockURL)
        do throws(RackError) {
            let evalWorkingDir: URL
            let shellWorkingDir: URL
            let resolvedTitle: String
            let pluginForGate: String?

            switch target {
            case let .projectDirectory(projectURL):
                let status = try UnsafeDarwinBridge.inspectPathStrict(projectURL.path)
                guard status.exists, !status.isSymlink else {
                    throw status.isSymlink
                        ? .configSymlinkDetected(
                            path: projectURL.path,
                            target: (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: projectURL.path)) ?? ""
                        )
                        : .ioError(path: projectURL.path, detail: "Project directory does not exist.")
                }
                evalWorkingDir = projectURL
                shellWorkingDir = projectURL
                resolvedTitle = title ?? "Shell · \(projectURL.lastPathComponent)"
                pluginForGate = nil

            case let .explicitSDK(plugin, version, projectDirectory):
                try VfoxService.validateIdentifier(plugin, label: "plugin")
                try VfoxService.validateIdentifier(version, label: "version")
                // Fail-closed provenance gate BEFORE creating/evaluating `.vfox.toml`.
                try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
                let tomlURL = sessionDir.appendingPathComponent(".vfox.toml", isDirectory: false)
                let tomlContent = Self.renderTransientVfoxTOML(plugin: plugin, version: version)
                try UnsafeDarwinBridge.createSecureFileAtomically(
                    atPath: tomlURL.path,
                    permissions: 0o600,
                    contents: Data(tomlContent.utf8)
                )
                evalWorkingDir = sessionDir
                shellWorkingDir = projectDirectory ?? paths.homeDirectoryURL
                resolvedTitle = title ?? "Shell · \(plugin)@\(version)"
                pluginForGate = plugin
            }

            let evaluatedEnv = try await envInspector.inspectEnvJSON(
                plugin: pluginForGate,
                workingDirectory: evalWorkingDir,
                full: false
            )

            try writeBootstrapFiles(
                sessionDir: sessionDir,
                evaluatedEnv: evaluatedEnv
            )

            let rawOrigZDOTDIR = baseEnvironment["ZDOTDIR"]
            let origZDOTDIR =
                (rawOrigZDOTDIR == sessionDir.path) ? nil : rawOrigZDOTDIR
            var additions: [String: String] = [
                "ZDOTDIR": sessionDir.path,
                "__CMDRACK_ORIG_ZDOTDIR_SET": origZDOTDIR != nil ? "1" : "0",
                "TERM": "xterm-256color",
                "COLORTERM": "truecolor",
                "LANG": baseEnvironment["LANG"] ?? "en_US.UTF-8",
            ]
            if let origZDOTDIR {
                additions["__CMDRACK_ORIG_ZDOTDIR"] = origZDOTDIR
            }

            var removals: Set<String> = [
                "__VFOX_CURTMPPATH",
                "__VFOX_PID",
                "__VFOX_SHELL",
                "__VFOX_ORIG_PATH",
                "__VFOX_INITIALIZED",
                "__VFOX_EXEC_VERSIONS",
            ]
            for key in baseEnvironment.keys where key.hasPrefix("__VFOX_") {
                removals.insert(key)
            }
            if origZDOTDIR == nil {
                removals.insert("__CMDRACK_ORIG_ZDOTDIR")
            }

            let spec = VfoxTerminalSessionSpec(
                sessionID: sessionID,
                title: resolvedTitle,
                sessionDirectoryURL: sessionDir,
                lockFileURL: lockURL,
                zdotdirURL: sessionDir,
                workingDirectoryURL: shellWorkingDir,
                executablePath: "/bin/zsh",
                arguments: ["-i"],
                environmentAdditions: additions,
                environmentRemovals: removals,
                evaluatedEnv: evaluatedEnv
            )
            return PreparedVfoxTerminalSession(spec: spec, lock: lock)
        } catch {
            lock.release(removeSessionDirectory: true)
            throw error
        }
    }

    // MARK: - Dual-File ZDOTDIR Bootstrap Rendering

    public static func renderTransientVfoxTOML(plugin: String, version: String) -> String {
        let escapedPlugin = plugin.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedVersion = version.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "[tools]\n\"\(escapedPlugin)\" = \"\(escapedVersion)\"\n"
    }

    public static func renderBootstrapZshenv(sessionDirectoryPath: String) -> String {
        let quotedSessionDir = VfoxService.posixSingleQuote(sessionDirectoryPath)
        return """
            # CmdRack isolated verification session (.zshenv)
            if [[ "${__CMDRACK_ORIG_ZDOTDIR_SET:-0}" == "1" ]]; then
              export ZDOTDIR="${__CMDRACK_ORIG_ZDOTDIR}"
            else
              unset ZDOTDIR
            fi
            unset __CMDRACK_ORIG_ZDOTDIR __CMDRACK_ORIG_ZDOTDIR_SET

            if [[ -r "${ZDOTDIR:-$HOME}/.zshenv" && "${ZDOTDIR:-$HOME}" != \(quotedSessionDir) ]]; then
              source "${ZDOTDIR:-$HOME}/.zshenv"
            fi

            if [[ -n "${ZDOTDIR+x}" ]]; then
              typeset -gx __CMDRACK_POST_ZSHENV_ZDOTDIR="${ZDOTDIR}"
              typeset -gx __CMDRACK_POST_ZSHENV_ZDOTDIR_SET="1"
            else
              typeset -gx __CMDRACK_POST_ZSHENV_ZDOTDIR=""
              typeset -gx __CMDRACK_POST_ZSHENV_ZDOTDIR_SET="0"
            fi
            export ZDOTDIR=\(quotedSessionDir)
            """ + "\n"
    }

    public static func renderBootstrapZshrc(sessionDirectoryPath: String, evaluatedEnv: VfoxEnvSnapshot) -> String {
        let qDir = VfoxService.posixSingleQuote(sessionDirectoryPath)
        var lines = [
            "# CmdRack isolated verification session (.zshrc)",
            "if [[ \"${__CMDRACK_POST_ZSHENV_ZDOTDIR_SET:-0}\" == \"1\" ]]; then",
            "  export ZDOTDIR=\"${__CMDRACK_POST_ZSHENV_ZDOTDIR}\"",
            "else",
            "  unset ZDOTDIR",
            "fi",
            "unset __CMDRACK_POST_ZSHENV_ZDOTDIR __CMDRACK_POST_ZSHENV_ZDOTDIR_SET",
            "if [[ -r \"${ZDOTDIR:-$HOME}/.zshrc\" && \"${ZDOTDIR:-$HOME}\" != \(qDir) ]]; then",
            "  source \"${ZDOTDIR:-$HOME}/.zshrc\"",
            "fi",
            "if (( ${+precmd_functions} )); then precmd_functions=(${precmd_functions:#_vfox_hook}); fi",
            "if (( ${+chpwd_functions} )); then chpwd_functions=(${chpwd_functions:#_vfox_hook}); fi",
            "unfunction _vfox_hook 2>/dev/null || true",
            "trap - EXIT 2>/dev/null || true",
            "if [[ -n \"${__VFOX_CURTMPPATH:-}\" ]]; then",
            "  typeset -a _cmdrack_filtered_path",
            "  _cmdrack_filtered_path=()",
            "  for _cmdrack_seg in \"${path[@]}\"; do",
            "    if [[ \"${_cmdrack_seg}\" != \"${__VFOX_CURTMPPATH}\" "
                + "&& \"${_cmdrack_seg}\" != \"${__VFOX_CURTMPPATH}/\"* ]]; then",
            "      _cmdrack_filtered_path+=(\"${_cmdrack_seg}\")",
            "    fi",
            "  done",
            "  path=(\"${_cmdrack_filtered_path[@]}\")",
            "  unset _cmdrack_filtered_path _cmdrack_seg",
            "fi",
            "unset __VFOX_CURTMPPATH __VFOX_PID __VFOX_SHELL __VFOX_ORIG_PATH __VFOX_INITIALIZED __VFOX_EXEC_VERSIONS",
        ]
        for key in evaluatedEnv.envVars.keys.sorted() {
            guard VfoxEnvInspector.isSafePOSIXEnvKey(key), !excludedEnvKeys.contains(key),
                !key.hasPrefix("__VFOX_"), !key.hasPrefix("__CMDRACK_"),
                let value = evaluatedEnv.envVars[key], !value.contains("\0")
            else { continue }
            lines.append("export \(key)=\(VfoxService.posixSingleQuote(value))")
        }
        let safePaths = evaluatedEnv.pathEntries.filter { !$0.isEmpty && !$0.contains("\0") }
        if !safePaths.isEmpty {
            lines.append("path=(\(safePaths.map(VfoxService.posixSingleQuote).joined(separator: " ")) \"${path[@]}\")")
            lines.append("export PATH")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func createSessionDirectoryAndLock(sessionDir: URL, lockURL: URL) throws(RackError) -> VfoxSessionLock {
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: paths.appSupportDirURL)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: paths.ptySessionsDirURL, permissions: 0o700)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: sessionDir, permissions: 0o700)
        let options: FileDescriptor.OpenOptions = [
            .create, .noFollow, .closeOnExec, FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK),
        ]
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                FilePath(lockURL.path), .readWrite, options: options,
                permissions: [.ownerRead, .ownerWrite], retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            try? FileManager.default.removeItem(at: sessionDir)
            throw .configSymlinkDetected(path: lockURL.path, target: "")
        } catch {
            try? FileManager.default.removeItem(at: sessionDir)
            throw .ioError(path: lockURL.path, detail: error.localizedDescription)
        }
        return VfoxSessionLock(fileDescriptor: fd, lockFileURL: lockURL, sessionDirectoryURL: sessionDir)
    }

    private func writeBootstrapFiles(sessionDir: URL, evaluatedEnv: VfoxEnvSnapshot) throws(RackError) {
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: sessionDir.appendingPathComponent(".zshenv", isDirectory: false).path,
            permissions: 0o600,
            contents: Data(Self.renderBootstrapZshenv(sessionDirectoryPath: sessionDir.path).utf8)
        )
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: sessionDir.appendingPathComponent(".zshrc", isDirectory: false).path,
            permissions: 0o600,
            contents: Data(
                Self.renderBootstrapZshrc(sessionDirectoryPath: sessionDir.path, evaluatedEnv: evaluatedEnv).utf8
            )
        )
    }
}

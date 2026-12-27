import AppKit
import Darwin
import Foundation
import Observation
import RackCore
import SwiftTerm
import System
import os

/// L4 interactive PTY execution runner backed by `SwiftTerm` (`TerminalView` + fresh `LocalProcess` per task).
///
/// Enforces CmdRack's PTY security & stability invariants:
/// 1. Single-task exclusive PTY lock; every task spawns a fresh `LocalProcess` so `sudo` timestamps never bleed across tasks.
/// 2. Raw PTY bytes are NEVER logged to OSLog, files, or diagnostics buffers (`setHostLogging(directory: nil)`).
/// 3. `TerminalViewDelegate` callbacks strictly avoid re-entering `feed(byteArray:)`.
/// 4. Auto-expands and focuses the terminal drawer whenever `requiresElevationHint == true` OR
///    `UnsafeDarwinBridge.isPTYEchoDisabled(fileDescriptor:)` returns `true`.
/// 5. Cancellation sends `0x03` (`Ctrl-C`) first; if signaling returns `EPERM` (root child process such as
///    `/usr/sbin/installer`), enters `isWaitingForElevatedProcessExit` and keeps the exclusive lock held
///    until the process genuinely exits.
@Observable
@MainActor
final class SwiftTermProcessRunner: InteractiveCommandRunning {
    private static let echoPollInterval: Duration = .milliseconds(150)
    private static let ctrlCGracePeriod: Duration = .milliseconds(1_500)
    private static let sigTermGracePeriod: Duration = .milliseconds(2_500)

    // MARK: - Observable UI State

    private(set) var isRunning = false
    private(set) var currentTaskTitle: String?
    private(set) var currentEngine: EngineKind?
    private(set) var currentCommandSummary: String?
    private(set) var isElevationPromptActive = false
    private(set) var isCancellationRequested = false
    private(set) var isWaitingForElevatedProcessExit = false
    private(set) var lastExitCode: Int32?
    private(set) var lastDurationMS: Int?
    private(set) var lastWasCancelled = false
    private(set) var activePID: Int32?

    /// Hook invoked by `AppShellState` to expand and focus the bottom terminal drawer automatically.
    @ObservationIgnored var onRequestDrawerExpandAndFocus: (@MainActor () -> Void)?

    /// Reusable AppKit `TerminalView` hosted inside `TerminalDrawerView`.
    @ObservationIgnored let terminalView: TerminalView

    // MARK: - Internal Coordination State

    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let logger: DiagnosticsLogger
    @ObservationIgnored private let windowSizeLock = OSAllocatedUnfairLock(
        initialState: winsize(ws_row: 24, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
    )
    @ObservationIgnored private let viewDelegateBridge: TerminalViewDelegateBridge

    @ObservationIgnored private var activeSession: ActiveSession?
    @ObservationIgnored private var lastLaunchFailure: (sessionID: UUID, error: RackError)?

    private final class ActiveSession {
        let id: UUID
        let spec: InteractiveCommandSpec
        let process: LocalProcess
        let bridge: LocalProcessDelegateBridge
        let startedAt: ContinuousClock.Instant
        let onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
        var continuation: CheckedContinuation<InteractiveCommandResult, any Error>?
        var wasCancelled = false
        var waitingForElevatedExit = false
        var echoMonitorTask: Task<Void, Never>?
        var cancelEscalationTask: Task<Void, Never>?

        init(
            id: UUID,
            spec: InteractiveCommandSpec,
            process: LocalProcess,
            bridge: LocalProcessDelegateBridge,
            startedAt: ContinuousClock.Instant,
            onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
        ) {
            self.id = id
            self.spec = spec
            self.process = process
            self.bridge = bridge
            self.startedAt = startedAt
            self.onEvent = onEvent
        }
    }

    init(
        paths: AppPaths = .live(),
        logger: DiagnosticsLogger = DiagnosticsLogger(processRole: .gui, category: "pty-runner")
    ) {
        self.paths = paths
        self.logger = logger

        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 760, height: 240))
        view.configureNativeColors()
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.allowMouseReporting = false
        view.optionAsMetaKey = true
        self.terminalView = view

        let bridge = TerminalViewDelegateBridge(windowSizeLock: windowSizeLock)
        self.viewDelegateBridge = bridge
        view.terminalDelegate = bridge
        updateCachedWindowSize(from: view)
    }

    // MARK: - InteractiveCommandRunning

    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> InteractiveCommandResult {
        if let existing = activeSession {
            throw .engineBusy(engine: spec.engine.rawValue, activeTask: existing.spec.taskTitle)
        }

        guard spec.executablePath.hasPrefix("/") else {
            throw .commandFailed(
                command: Self.redactedCommandLine(for: spec),
                exitCode: -1,
                stderrSummary: "Interactive command executable must be an absolute path."
            )
        }

        let sessionID = UUID()
        let commandSummary = Self.redactedCommandLine(for: spec)
        let startedAt = ContinuousClock().now
        updateCachedWindowSize(from: terminalView)

        // Reset terminal emulator modes (RIS `ESC c`) and scrollback cleanly before launching the fresh PTY session
        // so prior session modes (e.g. application cursor keys `ESC[?1h`) never leak across sessions.
        // Never feed from inside a TerminalViewDelegate callback; this runs on MainActor prior to launch.
        terminalView.resetToInitialState()
        terminalView.clearScrollback()
        terminalView.feedSender.feed(text: "$ \(commandSummary)\r\n")

        let feedSender = terminalView.feedSender
        let windowSizeLockRef = windowSizeLock
        let bridge = LocalProcessDelegateBridge(
            windowSizeLock: windowSizeLockRef,
            feedOutput: { slice in
                // Strictly forward bytes to SwiftTerm's Sendable TerminalFeedSender.
                // NEVER log, copy to diagnostics, or persist raw PTY bytes.
                feedSender.feed(byteArray: slice)
            },
            onTerminated: { [weak self] exitCode in
                Task { @MainActor [weak self] in
                    self?.handleProcessTerminated(sessionID: sessionID, exitCode: exitCode)
                }
            },
            onFailedToStart: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.handleProcessFailedToStart(sessionID: sessionID, error: error)
                }
            }
        )

        let deliveryQueue = DispatchQueue(label: "com.chonkybird.cmdrack.pty.\(sessionID.uuidString.lowercased())")
        let process = LocalProcess(delegate: bridge, dispatchQueue: deliveryQueue, directDelivery: false)
        // Explicitly enforce zero host byte logging.
        process.setHostLogging(directory: nil)

        let session = ActiveSession(
            id: sessionID,
            spec: spec,
            process: process,
            bridge: bridge,
            startedAt: startedAt,
            onEvent: onEvent
        )
        activeSession = session
        viewDelegateBridge.activeProcess = process

        isRunning = true
        currentTaskTitle = spec.taskTitle
        currentEngine = spec.engine
        currentCommandSummary = commandSummary
        isElevationPromptActive = spec.requiresElevationHint
        isCancellationRequested = false
        isWaitingForElevatedProcessExit = false
        lastExitCode = nil
        lastDurationMS = nil
        lastWasCancelled = false
        activePID = nil

        let envArray = buildInteractiveEnvironmentArray(for: spec, sessionID: sessionID)
        let workingDir = spec.workingDirectory ?? paths.homeDirectoryURL.path

        logger.info("Starting interactive PTY task [\(spec.engine.rawValue)]: \(commandSummary)")

        let launchResult = process.startProcessChecked(
            executable: spec.executablePath,
            args: spec.arguments,
            environment: envArray,
            execName: nil,
            currentDirectory: workingDir
        )

        switch launchResult {
        case .success:
            let pid = process.shellPid > 0 ? Int32(process.shellPid) : nil
            activePID = pid

            if spec.requiresElevationHint {
                onRequestDrawerExpandAndFocus?()
                focusTerminal()
                await onEvent?(.elevationPromptDetected)
            }

            await onEvent?(.started(pid: pid))
            startEchoMonitor(for: session)

        case let .failure(localError):
            clearActiveSession(sessionID: sessionID)
            let detail = CredentialRedactor.redact("Failed to launch interactive PTY process: \(localError)")
            logger.error(detail)
            throw .commandFailed(command: commandSummary, exitCode: -1, stderrSummary: detail)
        }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard let current = self.activeSession, current.id == sessionID else {
                        if let failure = self.lastLaunchFailure, failure.sessionID == sessionID {
                            self.lastLaunchFailure = nil
                            continuation.resume(throwing: failure.error)
                            return
                        }
                        continuation.resume(
                            returning: InteractiveCommandResult(
                                exitCode: self.lastExitCode ?? -1,
                                wasCancelled: self.lastWasCancelled,
                                durationMS: self.lastDurationMS ?? 0
                            )
                        )
                        return
                    }
                    current.continuation = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    await self?.cancelActiveProcess()
                }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .commandFailed(
                command: commandSummary,
                exitCode: -1,
                stderrSummary: CredentialRedactor.redact(error.localizedDescription)
            )
        }
    }

    func cancelActiveProcess() async {
        guard let session = activeSession else { return }

        session.wasCancelled = true
        isCancellationRequested = true
        logger.notice("Cancellation requested for interactive PTY task: \(session.spec.taskTitle)")
        await session.onEvent?(.cancellationRequested)

        // Step 1: Send Ctrl-C (0x03) over the PTY so interactive prompts & brew clean up cleanly.
        let ctrlC: [UInt8] = [0x03]
        session.process.send(data: ctrlC[...])

        guard session.cancelEscalationTask == nil else {
            return
        }

        let sessionID = session.id
        session.cancelEscalationTask = Task { @MainActor [weak self] in
            await self?.runCancelEscalation(sessionID: sessionID)
        }
    }

    // MARK: - UI Helpers

    func focusTerminal() {
        terminalView.window?.makeFirstResponder(terminalView)
    }

    func clearDisplay() {
        guard !isRunning else { return }
        terminalView.resetToInitialState()
        terminalView.clearScrollback()
        currentCommandSummary = nil
        lastExitCode = nil
        lastDurationMS = nil
        lastWasCancelled = false
    }

    func copyCommandSummaryToPasteboard() {
        guard let summary = currentCommandSummary, !summary.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(CredentialRedactor.redact(summary), forType: .string)
    }

    // MARK: - Private Monitoring & Cancellation Escalation

    private func startEchoMonitor(for session: ActiveSession) {
        let sessionID = session.id
        session.echoMonitorTask = Task { @MainActor [weak self] in
            var lastEchoDisabled = session.spec.requiresElevationHint
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.echoPollInterval)
                guard let self, let current = self.activeSession, current.id == sessionID else {
                    return
                }

                let echoDisabled = Self.inspectPTYEchoDisabled(for: current.process)
                if echoDisabled && !lastEchoDisabled {
                    lastEchoDisabled = true
                    self.isElevationPromptActive = true
                    self.onRequestDrawerExpandAndFocus?()
                    self.focusTerminal()
                    self.logger.notice(
                        "PTY echo disabled detected; expanding terminal drawer for \(current.spec.taskTitle)"
                    )
                    await current.onEvent?(.elevationPromptDetected)
                } else if !echoDisabled && lastEchoDisabled && !current.spec.requiresElevationHint {
                    lastEchoDisabled = false
                    self.isElevationPromptActive = false
                }
            }
        }
    }

    private func runCancelEscalation(sessionID: UUID) async {
        try? await Task.sleep(for: Self.ctrlCGracePeriod)
        guard let session = activeSession, session.id == sessionID else {
            return
        }

        let pid = session.process.shellPid
        guard pid > 0 else {
            return
        }

        if Self.signalProcessOrGroup(pid: pid, signal: SIGTERM) == .permissionDenied {
            await enterWaitingForElevatedProcessExit(session: session)
            return
        }

        try? await Task.sleep(for: Self.sigTermGracePeriod)
        guard let stillActive = activeSession, stillActive.id == sessionID else {
            return
        }

        let remainingPID = stillActive.process.shellPid
        guard remainingPID > 0 else {
            return
        }

        if Self.signalProcessOrGroup(pid: remainingPID, signal: SIGKILL) == .permissionDenied {
            await enterWaitingForElevatedProcessExit(session: stillActive)
        }
    }

    private func enterWaitingForElevatedProcessExit(session: ActiveSession) async {
        guard !session.waitingForElevatedExit else { return }
        session.waitingForElevatedExit = true
        isWaitingForElevatedProcessExit = true
        onRequestDrawerExpandAndFocus?()
        logger.warning(
            "Signal returned EPERM for \(session.spec.taskTitle); holding exclusive lock until elevated process exits."
        )
        await session.onEvent?(.waitingForElevatedProcessExit)
    }

    private enum SignalOutcome {
        case delivered
        case notFound
        case permissionDenied
        case otherError
    }

    private static func signalProcessOrGroup(pid: pid_t, signal: Int32) -> SignalOutcome {
        guard pid > 0 else { return .notFound }

        // Signal the child's session process group first (forkpty creates a new session with pgid == pid).
        if Darwin.kill(-pid, signal) == 0 {
            return .delivered
        }
        let groupErrno = Darwin.errno
        if groupErrno == EPERM {
            return .permissionDenied
        }

        // Fall back to signaling the direct child PID if process group signaling returned ESRCH.
        if Darwin.kill(pid, signal) == 0 {
            return .delivered
        }
        let pidErrno = Darwin.errno
        if pidErrno == EPERM {
            return .permissionDenied
        }
        if pidErrno == ESRCH {
            return .notFound
        }
        return .otherError
    }

    private static func inspectPTYEchoDisabled(for process: LocalProcess) -> Bool {
        switch process.duplicatePrimaryDescriptor() {
        case let .success(descriptor):
            guard let fd = descriptor else { return false }
            defer {
                try? FileDescriptor(rawValue: fd).close()
            }
            return UnsafeDarwinBridge.isPTYEchoDisabled(fileDescriptor: fd)
        case .failure:
            return false
        }
    }

    // MARK: - Process Termination Handlers

    private func handleProcessTerminated(sessionID: UUID, exitCode: Int32?) {
        guard let session = activeSession, session.id == sessionID else {
            return
        }

        let elapsed = session.startedAt.duration(to: ContinuousClock().now)
        let durationMS = Self.milliseconds(from: elapsed)
        let resolvedExitCode = exitCode ?? (session.wasCancelled ? 130 : -1)
        let wasCancelled = session.wasCancelled
        let continuation = session.continuation
        let onEvent = session.onEvent

        clearActiveSession(sessionID: sessionID)
        lastExitCode = resolvedExitCode
        lastDurationMS = durationMS
        lastWasCancelled = wasCancelled

        if wasCancelled {
            terminalView.feed(text: "\r\n[CmdRack] Task cancelled (exit \(resolvedExitCode))\r\n")
        } else {
            terminalView.feed(text: "\r\n[CmdRack] Finished with exit code \(resolvedExitCode)\r\n")
        }

        logger.info(
            "Interactive PTY task finished [exit=\(resolvedExitCode), cancelled=\(wasCancelled), ms=\(durationMS)]"
        )

        Task {
            await onEvent?(.exited(exitCode: resolvedExitCode, durationMS: durationMS))
        }

        continuation?.resume(
            returning: InteractiveCommandResult(
                exitCode: resolvedExitCode,
                wasCancelled: wasCancelled,
                durationMS: durationMS
            )
        )
    }

    private func handleProcessFailedToStart(sessionID: UUID, error: LocalProcessError) {
        guard let session = activeSession, session.id == sessionID else {
            return
        }

        let continuation = session.continuation
        let commandSummary = Self.redactedCommandLine(for: session.spec)
        let detail = CredentialRedactor.redact("Interactive PTY process failed to start: \(error)")

        clearActiveSession(sessionID: sessionID)
        lastExitCode = -1
        lastWasCancelled = false
        logger.error(detail)

        let rackError = RackError.commandFailed(
            command: commandSummary,
            exitCode: -1,
            stderrSummary: detail
        )
        if let continuation {
            continuation.resume(throwing: rackError)
        } else {
            lastLaunchFailure = (sessionID: sessionID, error: rackError)
        }
    }

    private func clearActiveSession(sessionID: UUID) {
        guard let session = activeSession, session.id == sessionID else {
            return
        }
        session.echoMonitorTask?.cancel()
        session.cancelEscalationTask?.cancel()
        session.continuation = nil
        activeSession = nil
        viewDelegateBridge.activeProcess = nil

        isRunning = false
        isElevationPromptActive = false
        isCancellationRequested = false
        isWaitingForElevatedProcessExit = false
        activePID = nil
    }

    // MARK: - Environment & Formatting Helpers

    private func buildInteractiveEnvironmentArray(
        for spec: InteractiveCommandSpec,
        sessionID: UUID
    ) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for (key, value) in paths.environment {
            env[key] = value
        }

        let homebrewBin = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true).path
        let homebrewSbin = paths.homebrewPrefixURL.appendingPathComponent("sbin", isDirectory: true).path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let existingParts = existingPath.split(separator: ":").map(String.init)
        var orderedParts = [homebrewBin, homebrewSbin]
        for part in existingParts where !orderedParts.contains(part) {
            orderedParts.append(part)
        }
        env["PATH"] = orderedParts.joined(separator: ":")

        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"

        let pid = ProcessInfo.processInfo.processIdentifier
        env["HOMEBREW_LOCK_CONTEXT"] =
            "CmdRack(gui, pid=\(pid), req=\(sessionID.uuidString.lowercased()))"

        // Interactive GUI PTY sessions allow `sudo` when needed; apply caller removals
        // before caller additions so disabled-proxy runs never inherit host proxy env vars.
        env.removeValue(forKey: "HOMEBREW_NO_SUDO")
        for key in spec.environmentRemovals {
            env.removeValue(forKey: key)
        }
        for (key, value) in spec.environmentAdditions {
            env[key] = value
        }

        return env.keys.sorted().compactMap { key in
            guard let value = env[key] else { return nil }
            return "\(key)=\(value)"
        }
    }

    private func updateCachedWindowSize(from view: TerminalView) {
        let dimensions = view.terminalDimensions
        let rows = UInt16(max(1, min(Int(UInt16.max), dimensions.rows)))
        let cols = UInt16(max(1, min(Int(UInt16.max), dimensions.cols)))
        let size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        windowSizeLock.withLock { $0 = size }
    }

    private static func redactedCommandLine(for spec: InteractiveCommandSpec) -> String {
        let executableName = URL(fileURLWithPath: spec.executablePath).lastPathComponent
        let parts = [executableName] + spec.arguments
        return CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(parts.joined(separator: " ")),
            maxLength: 300
        )
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}

// MARK: - TerminalViewDelegate Bridge (Zero feed(byteArray:) Re-Entrancy)

@MainActor
private final class TerminalViewDelegateBridge: NSObject, TerminalViewDelegate {
    private let windowSizeLock: OSAllocatedUnfairLock<winsize>
    var activeProcess: LocalProcess?

    init(windowSizeLock: OSAllocatedUnfairLock<winsize>) {
        self.windowSizeLock = windowSizeLock
        super.init()
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let rows = UInt16(max(1, min(Int(UInt16.max), newRows)))
        let cols = UInt16(max(1, min(Int(UInt16.max), newCols)))
        let snapshot = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        windowSizeLock.withLock { $0 = snapshot }
        if let process = activeProcess {
            var mutableSize = snapshot
            _ = process.updateWindowSize(&mutableSize)
        }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // Forward user keystrokes directly to the active LocalProcess without touching TerminalView.feed.
        activeProcess?.send(data: data)
    }

    func scrolled(source: TerminalView, position: Double) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        request.openDefault()
    }

    func bell(source: TerminalView) {
        source.playDefaultBell()
    }

    // Intentionally inherit SwiftTerm's default no-op `clipboardCopy` and `nil`-returning
    // `clipboardRead` so untrusted OSC 52 sequences from child brew/vfox scripts cannot
    // read or overwrite the macOS pasteboard (AppKit Cmd+C / Cmd+V still work natively).
}

// MARK: - LocalProcessDelegate Bridge

private final class LocalProcessDelegateBridge: LocalProcessDelegate, @unchecked Sendable {
    private let windowSizeLock: OSAllocatedUnfairLock<winsize>
    private let feedOutput: @Sendable (ArraySlice<UInt8>) -> Void
    private let onTerminated: @Sendable (Int32?) -> Void
    private let onFailedToStart: @Sendable (LocalProcessError) -> Void

    init(
        windowSizeLock: OSAllocatedUnfairLock<winsize>,
        feedOutput: @escaping @Sendable (ArraySlice<UInt8>) -> Void,
        onTerminated: @escaping @Sendable (Int32?) -> Void,
        onFailedToStart: @escaping @Sendable (LocalProcessError) -> Void
    ) {
        self.windowSizeLock = windowSizeLock
        self.feedOutput = feedOutput
        self.onTerminated = onTerminated
        self.onFailedToStart = onFailedToStart
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        onTerminated(exitCode)
    }

    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        onFailedToStart(error)
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        feedOutput(slice)
    }

    func getWindowSize() -> winsize {
        windowSizeLock.withLock { $0 }
    }
}

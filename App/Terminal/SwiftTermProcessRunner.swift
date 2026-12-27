import AppKit
import Darwin
import Foundation
import Observation
import RackCore
import SwiftTerm
import os

/// L4 interactive PTY execution runner backed by `SwiftTerm` (`TerminalView` + fresh `LocalProcess` per task).
///
/// Enforces CmdRack's PTY security & stability invariants:
/// 1. Single-task exclusive PTY lock; fresh `LocalProcess` per task so `sudo` timestamps never bleed.
/// 2. Raw PTY bytes are NEVER logged to OSLog, files, or diagnostics buffers (`setHostLogging(directory: nil)`).
/// 3. `TerminalViewDelegate` callbacks never re-enter `feed(byteArray:)` and keep OSC 52 defaults (ISSUE-025).
/// 4. Auto-expands/focuses drawer when `requiresElevationHint` or `isPTYEchoDisabled` triggers.
/// 5. On cancellation or termination, polls `Darwin.kill(-pgid, 0)` on `EPERM` until `ESRCH` before
///    releasing the exclusive lock or resuming the continuation.
@Observable
@MainActor
final class SwiftTermProcessRunner: InteractiveCommandRunning {
    private static let echoPollInterval: Duration = .milliseconds(150)
    private static let ctrlCGracePeriod: Duration = .milliseconds(1_500)
    private static let sigTermGracePeriod: Duration = .milliseconds(2_500)
    private static let epermExitPollInterval: Duration = .milliseconds(250)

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

    @ObservationIgnored var onRequestDrawerExpandAndFocus: (@MainActor () -> Void)?
    @ObservationIgnored let terminalView: TerminalView
    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let logger: DiagnosticsLogger
    @ObservationIgnored private let windowSizeLock = OSAllocatedUnfairLock(
        initialState: winsize(ws_row: 24, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
    )
    @ObservationIgnored private let viewDelegateBridge: TerminalViewDelegateBridge
    @ObservationIgnored private var activeSession: ActiveSession?
    @ObservationIgnored private var lastLaunchFailure: (sessionID: UUID, error: RackError)?

    var activeProcess: LocalProcess? { activeSession?.process }

    private final class ActiveSession {
        let id: UUID
        let spec: InteractiveCommandSpec
        let process: LocalProcess
        let bridge: LocalProcessDelegateBridge
        let startedAt: ContinuousClock.Instant
        let onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
        var lastKnownPGID: pid_t = 0
        var continuation: CheckedContinuation<InteractiveCommandResult, any Error>?
        var wasCancelled = false
        var waitingForElevatedExit = false
        var isFinalizingTermination = false
        var echoMonitorTask: Task<Void, Never>?
        var cancelEscalationTask: Task<Void, Never>?
        var exitPollTask: Task<Void, Never>?

        init(
            id: UUID, spec: InteractiveCommandSpec, process: LocalProcess, bridge: LocalProcessDelegateBridge,
            startedAt: ContinuousClock.Instant, onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
        ) {
            (self.id, self.spec, self.process, self.bridge) = (id, spec, process, bridge)
            (self.startedAt, self.onEvent) = (startedAt, onEvent)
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
        let initialSize = PTYProcessHelpers.clampedWindowSize(from: view)
        windowSizeLock.withLock { $0 = initialSize }
    }

    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> InteractiveCommandResult {
        if let existing = activeSession {
            throw .engineBusy(engine: spec.engine.rawValue, activeTask: existing.spec.taskTitle)
        }
        guard spec.executablePath.hasPrefix("/") else {
            throw .commandFailed(
                command: PTYProcessHelpers.redactedCommandLine(for: spec),
                exitCode: -1,
                stderrSummary: "Interactive command executable must be an absolute path."
            )
        }

        let sessionID = UUID()
        let commandSummary = PTYProcessHelpers.redactedCommandLine(for: spec)
        let startedAt = ContinuousClock().now
        let currentSize = PTYProcessHelpers.clampedWindowSize(from: terminalView)
        windowSizeLock.withLock { $0 = currentSize }
        terminalView.resetToInitialState()
        terminalView.clearScrollback()
        terminalView.feedSender.feed(text: "$ \(commandSummary)\r\n")

        let feedSender = terminalView.feedSender
        let bridge = LocalProcessDelegateBridge(
            windowSizeLock: windowSizeLock,
            feedOutput: { slice in feedSender.feed(byteArray: slice) },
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

        let queue = DispatchQueue(label: "com.chonkybird.cmdrack.pty.\(sessionID.uuidString.lowercased())")
        let process = LocalProcess(delegate: bridge, dispatchQueue: queue, directDelivery: false)
        process.setHostLogging(directory: nil)

        let session = ActiveSession(
            id: sessionID, spec: spec, process: process, bridge: bridge, startedAt: startedAt, onEvent: onEvent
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

        let envArray = PTYProcessHelpers.buildInteractiveEnvironmentArray(
            paths: paths, spec: spec, sessionID: sessionID
        )
        let workingDir = spec.workingDirectory ?? paths.homeDirectoryURL.path
        logger.info("Starting interactive PTY task [\(spec.engine.rawValue)]: \(commandSummary)")

        switch process.startProcessChecked(
            executable: spec.executablePath,
            args: spec.arguments,
            environment: envArray,
            execName: nil,
            currentDirectory: workingDir
        ) {
        case .success:
            let pid = process.shellPid > 0 ? Int32(process.shellPid) : nil
            session.lastKnownPGID = pid ?? 0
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
        guard let session = activeSession, !session.isFinalizingTermination, !session.waitingForElevatedExit else {
            return
        }
        session.wasCancelled = true
        isCancellationRequested = true
        logger.notice("Cancellation requested for interactive PTY task: \(session.spec.taskTitle)")
        await session.onEvent?(.cancellationRequested)
        session.process.send(data: [0x03][...])
        guard session.cancelEscalationTask == nil else { return }
        let sessionID = session.id
        session.cancelEscalationTask = Task { @MainActor [weak self] in
            await self?.runCancelEscalation(sessionID: sessionID)
        }
    }

    func focusTerminal() { terminalView.window?.makeFirstResponder(terminalView) }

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

    // MARK: - Monitoring, Cancellation Escalation & EPERM Process-Group Guard

    private func startEchoMonitor(for session: ActiveSession) {
        let sessionID = session.id
        session.echoMonitorTask = Task { @MainActor [weak self] in
            var lastEchoDisabled = session.spec.requiresElevationHint
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.echoPollInterval)
                guard let self, let current = self.activeSession, current.id == sessionID else { return }
                let echoDisabled = PTYProcessHelpers.inspectPTYEchoDisabled(for: current.process)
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
        guard let session = activeSession, session.id == sessionID else { return }
        let pid = session.process.shellPid > 0 ? session.process.shellPid : session.lastKnownPGID
        guard pid > 0 else { return }
        if PTYProcessHelpers.signalProcessOrGroup(pid: pid, signal: SIGTERM) == .permissionDenied {
            await enterWaitingForElevatedProcessExit(session: session)
            return
        }
        try? await Task.sleep(for: Self.sigTermGracePeriod)
        guard let stillActive = activeSession, stillActive.id == sessionID else { return }
        let remainingPID = stillActive.process.shellPid > 0 ? stillActive.process.shellPid : stillActive.lastKnownPGID
        guard remainingPID > 0 else { return }
        if PTYProcessHelpers.signalProcessOrGroup(pid: remainingPID, signal: SIGKILL) == .permissionDenied {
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

    // MARK: - Termination Handlers

    private func handleProcessTerminated(sessionID: UUID, exitCode: Int32?) {
        guard let session = activeSession, session.id == sessionID, !session.isFinalizingTermination else { return }
        session.isFinalizingTermination = true
        session.echoMonitorTask?.cancel()
        session.cancelEscalationTask?.cancel()

        let pgid = session.process.shellPid > 0 ? session.process.shellPid : session.lastKnownPGID
        session.exitPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.waitForProcessGroupExitIfNeeded(session: session, pgid: pgid)
            self.finalizeTerminatedSession(sessionID: sessionID, exitCode: exitCode)
        }
    }

    private func waitForProcessGroupExitIfNeeded(session: ActiveSession, pgid: pid_t) async {
        guard pgid > 0 else { return }
        var sameUserPolls = 0
        while !Task.isCancelled {
            if Darwin.kill(-pgid, 0) == 0 {
                if session.waitingForElevatedExit {
                    try? await Task.sleep(for: Self.epermExitPollInterval)
                    continue
                }
                sameUserPolls += 1
                if sameUserPolls >= 10 { break }
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            if Darwin.errno == EPERM {
                await enterWaitingForElevatedProcessExit(session: session)
                try? await Task.sleep(for: Self.epermExitPollInterval)
                continue
            }
            // ESRCH (or non-EPERM terminal errno): process group exited cleanly.
            break
        }
    }

    private func finalizeTerminatedSession(sessionID: UUID, exitCode: Int32?) {
        guard let session = activeSession, session.id == sessionID else { return }
        let elapsed = session.startedAt.duration(to: ContinuousClock().now)
        let durationMS = PTYProcessHelpers.milliseconds(from: elapsed)
        let resolvedExitCode = exitCode ?? (session.wasCancelled ? 130 : -1)
        let wasCancelled = session.wasCancelled
        let continuation = session.continuation
        let onEvent = session.onEvent

        clearActiveSession(sessionID: sessionID)
        lastExitCode = resolvedExitCode
        lastDurationMS = durationMS
        lastWasCancelled = wasCancelled

        let footer =
            wasCancelled
            ? "\r\n[CmdRack] Task cancelled (exit \(resolvedExitCode))\r\n"
            : "\r\n[CmdRack] Finished with exit code \(resolvedExitCode)\r\n"
        terminalView.feed(text: footer)
        logger.info(
            "Interactive PTY task finished [exit=\(resolvedExitCode), cancelled=\(wasCancelled), ms=\(durationMS)]"
        )

        Task { await onEvent?(.exited(exitCode: resolvedExitCode, durationMS: durationMS)) }
        continuation?.resume(
            returning: InteractiveCommandResult(
                exitCode: resolvedExitCode, wasCancelled: wasCancelled, durationMS: durationMS
            )
        )
    }

    private func handleProcessFailedToStart(sessionID: UUID, error: LocalProcessError) {
        guard let session = activeSession, session.id == sessionID else { return }
        let continuation = session.continuation
        let commandSummary = PTYProcessHelpers.redactedCommandLine(for: session.spec)
        let detail = CredentialRedactor.redact("Interactive PTY process failed to start: \(error)")
        clearActiveSession(sessionID: sessionID)
        lastExitCode = -1
        lastWasCancelled = false
        logger.error(detail)
        let rackError = RackError.commandFailed(command: commandSummary, exitCode: -1, stderrSummary: detail)
        if let continuation {
            continuation.resume(throwing: rackError)
        } else {
            lastLaunchFailure = (sessionID: sessionID, error: rackError)
        }
    }

    private func clearActiveSession(sessionID: UUID) {
        guard let session = activeSession, session.id == sessionID else { return }
        session.echoMonitorTask?.cancel()
        session.cancelEscalationTask?.cancel()
        session.exitPollTask?.cancel()
        session.continuation = nil
        activeSession = nil
        viewDelegateBridge.activeProcess = nil
        isRunning = false
        isElevationPromptActive = false
        isCancellationRequested = false
        isWaitingForElevatedProcessExit = false
        activePID = nil
    }
}

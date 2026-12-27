import AppKit
import Darwin
import Foundation
import Observation
import RackCore
import SwiftTerm
import os

struct TerminalTabItem: Identifiable, Sendable, Equatable {
    let id: UUID
    let title: String
    let isPinnedTaskSlot: Bool
    let isExited: Bool
}

/// Coordinates multi-tab PTY sessions inside the bottom terminal drawer:
/// - **Tab 0** (`taskTabID`): pinned Task Runner slot owned by `SwiftTermProcessRunner` (`Lane B`).
/// - **Tab 1..8** (`maxInteractiveTabs = 8`): isolated interactive Zsh verification tabs backed by
///   `VfoxTerminalSessionBuilder` (`0o700` dir, `session.lock`, dual-file `ZDOTDIR`, `Lane C`).
/// Idle interactive verification tabs NEVER block `Cmd+Q`.
@Observable
@MainActor
final class TerminalSessionManager {
    static let taskTabID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    static let maxInteractiveTabs = 8

    private(set) var tabs: [TerminalTabItem] = [
        TerminalTabItem(
            id: taskTabID,
            title: String(
                localized: "vfox.terminal.tab.task_runner",
                defaultValue: "Task Runner",
                table: "VfoxWorkbench"
            ),
            isPinnedTaskSlot: true,
            isExited: false
        )
    ]
    var activeTabID: UUID = taskTabID
    private(set) var pendingInteractiveOpens = 0

    @ObservationIgnored let taskRunner: SwiftTermProcessRunner
    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let sessionBuilder: VfoxTerminalSessionBuilder
    @ObservationIgnored private let logger: DiagnosticsLogger
    @ObservationIgnored private weak var hostView: TerminalTabHostNSView?
    @ObservationIgnored private var hasPendingFocus = false
    @ObservationIgnored private var interactiveSessions: [UUID: InteractiveTabSession] = [:]

    var interactiveTabCount: Int { max(0, tabs.count - 1) }
    var canOpenInteractiveTab: Bool { tabs.count - 1 + pendingInteractiveOpens < Self.maxInteractiveTabs }
    var isTaskTabActive: Bool { activeTabID == Self.taskTabID }

    private final class InteractiveTabSession {
        let id: UUID
        let title: String
        let view: TerminalView
        let viewBridge: TerminalViewDelegateBridge
        let processBridge: LocalProcessDelegateBridge
        let process: LocalProcess
        let windowSizeLock: OSAllocatedUnfairLock<winsize>
        let sessionSpec: VfoxTerminalSessionSpec
        let lock: VfoxSessionLock
        var lastKnownPGID: pid_t = 0
        var isExited = false

        init(
            id: UUID,
            title: String,
            view: TerminalView,
            viewBridge: TerminalViewDelegateBridge,
            processBridge: LocalProcessDelegateBridge,
            process: LocalProcess,
            windowSizeLock: OSAllocatedUnfairLock<winsize>,
            sessionSpec: VfoxTerminalSessionSpec,
            lock: VfoxSessionLock
        ) {
            self.id = id
            self.title = title
            self.view = view
            self.viewBridge = viewBridge
            self.processBridge = processBridge
            self.process = process
            self.windowSizeLock = windowSizeLock
            self.sessionSpec = sessionSpec
            self.lock = lock
        }
    }

    init(
        paths: AppPaths,
        provenanceVerifier: VfoxProvenanceVerifier,
        commandRunner: any CommandRunning,
        taskRunner: SwiftTermProcessRunner,
        logger: DiagnosticsLogger
    ) {
        self.paths = paths
        self.sessionBuilder = VfoxTerminalSessionBuilder(
            paths: paths,
            provenanceVerifier: provenanceVerifier,
            commandRunner: commandRunner,
            processRole: .gui
        )
        self.taskRunner = taskRunner
        self.logger = logger
    }

    func attachHostView(_ host: TerminalTabHostNSView) {
        self.hostView = host
        host.register(
            view: taskRunner.terminalView,
            processProvider: { [weak taskRunner] in taskRunner?.activeProcess },
            for: Self.taskTabID
        )
        for (id, session) in interactiveSessions {
            host.register(
                view: session.view,
                processProvider: { [weak session] in session?.process },
                for: id
            )
        }
        let shouldFocus = hasPendingFocus
        hasPendingFocus = false
        host.setActiveSession(activeTabID, focus: shouldFocus)
    }

    func selectTab(id: UUID, focus: Bool = true) {
        guard id == Self.taskTabID || interactiveSessions[id] != nil else { return }
        activeTabID = id
        if let hostView {
            hasPendingFocus = false
            hostView.setActiveSession(id, focus: focus)
        } else if focus {
            hasPendingFocus = true
        }
    }

    func focusActiveTerminal() {
        if let hostView {
            hasPendingFocus = false
            hostView.setActiveSession(activeTabID, focus: true)
        } else {
            hasPendingFocus = true
        }
        if activeTabID == Self.taskTabID {
            taskRunner.focusTerminal()
        }
    }

    @discardableResult
    func openVerifiedShellTab(
        target: VfoxTerminalSessionTarget,
        title: String? = nil,
        isFixtureMode: Bool = false
    ) async throws(RackError) -> UUID {
        guard canOpenInteractiveTab else {
            throw .commandFailed(
                command: "open-terminal-tab",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary: "Maximum of \(Self.maxInteractiveTabs) interactive terminal tabs reached."
            )
        }

        pendingInteractiveOpens += 1
        var reservationActive = true
        defer {
            if reservationActive {
                pendingInteractiveOpens = max(0, pendingInteractiveOpens - 1)
            }
        }

        let prepared = try await sessionBuilder.buildSession(
            target: target,
            title: title,
            baseEnvironment: ProcessInfo.processInfo.environment
        )
        guard !Task.isCancelled else {
            prepared.lock.release(removeSessionDirectory: true)
            throw .commandFailed(
                command: "open-terminal-tab",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary: "Opening interactive terminal tab was cancelled."
            )
        }
        let sessionID = prepared.spec.sessionID
        let tabTitle = prepared.spec.title

        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 760, height: 240))
        view.configureNativeColors()
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.allowMouseReporting = false
        view.optionAsMetaKey = true

        let dims = view.terminalDimensions
        let sizeLock = OSAllocatedUnfairLock(
            initialState: winsize(
                ws_row: UInt16(max(1, min(Int(UInt16.max), dims.rows))),
                ws_col: UInt16(max(1, min(Int(UInt16.max), dims.cols))),
                ws_xpixel: 0,
                ws_ypixel: 0
            )
        )
        let viewBridge = TerminalViewDelegateBridge(windowSizeLock: sizeLock)
        view.terminalDelegate = viewBridge

        let feedSender = view.feedSender
        let processBridge = LocalProcessDelegateBridge(
            windowSizeLock: sizeLock,
            feedOutput: { slice in feedSender.feed(byteArray: slice) },
            onTerminated: { [weak self] exitCode in
                Task { @MainActor [weak self] in
                    self?.handleInteractiveExit(sessionID: sessionID, exitCode: exitCode)
                }
            },
            onFailedToStart: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.handleInteractiveStartFailure(sessionID: sessionID, error: error)
                }
            }
        )

        let queue = DispatchQueue(label: "com.chonkybird.cmdrack.shelltab.\(sessionID.uuidString.lowercased())")
        let process = LocalProcess(delegate: processBridge, dispatchQueue: queue, directDelivery: false)
        process.setHostLogging(directory: nil)
        viewBridge.activeProcess = process

        let session = InteractiveTabSession(
            id: sessionID,
            title: tabTitle,
            view: view,
            viewBridge: viewBridge,
            processBridge: processBridge,
            process: process,
            windowSizeLock: sizeLock,
            sessionSpec: prepared.spec,
            lock: prepared.lock
        )

        interactiveSessions[sessionID] = session
        tabs.append(TerminalTabItem(id: sessionID, title: tabTitle, isPinnedTaskSlot: false, isExited: false))
        pendingInteractiveOpens = max(0, pendingInteractiveOpens - 1)
        reservationActive = false
        hostView?.register(
            view: view,
            processProvider: { [weak session] in session?.process },
            for: sessionID
        )

        if isFixtureMode {
            view.feedSender.feed(text: "[CmdRack Preview] Isolated shell ready for \(tabTitle)\r\n")
            selectTab(id: sessionID, focus: true)
            return sessionID
        }

        let envArray = buildShellEnvironmentArray(for: prepared.spec)
        let result = process.startProcessChecked(
            executable: prepared.spec.executablePath,
            args: prepared.spec.arguments,
            environment: envArray,
            execName: nil,
            currentDirectory: prepared.spec.workingDirectoryURL.path
        )
        switch result {
        case .success:
            session.lastKnownPGID = process.shellPid > 0 ? process.shellPid : 0
            selectTab(id: sessionID, focus: true)
            logger.info("Opened interactive verified shell tab '\(tabTitle)'.")
            return sessionID
        case let .failure(localError):
            closeTab(id: sessionID)
            let detail = CredentialRedactor.redact("Failed to launch verified shell tab: \(localError)")
            throw .commandFailed(command: prepared.spec.executablePath, exitCode: -1, stderrSummary: detail)
        }
    }

    func closeTab(id: UUID) {
        guard id != Self.taskTabID, let session = interactiveSessions.removeValue(forKey: id) else { return }
        let pgid = session.process.shellPid > 0 ? session.process.shellPid : session.lastKnownPGID
        if !session.isExited, pgid > 0 {
            _ = Darwin.kill(-pgid, SIGHUP)
        }
        session.viewBridge.activeProcess = nil
        hostView?.unregister(sessionID: id)
        session.lock.release(removeSessionDirectory: true)
        tabs.removeAll { $0.id == id }
        if activeTabID == id {
            let fallbackID = tabs.last?.id ?? Self.taskTabID
            selectTab(id: fallbackID, focus: false)
        }
    }

    func closeAllInteractiveTabs() {
        let ids = Array(interactiveSessions.keys)
        for id in ids {
            closeTab(id: id)
        }
    }

    private func handleInteractiveExit(sessionID: UUID, exitCode: Int32?) {
        guard let session = interactiveSessions[sessionID] else { return }
        session.isExited = true
        let code = exitCode ?? 0
        session.view.feed(text: "\r\n[CmdRack] Shell exited (\(code)).\r\n")
        if let idx = tabs.firstIndex(where: { $0.id == sessionID }) {
            let existing = tabs[idx]
            tabs[idx] = TerminalTabItem(
                id: existing.id, title: existing.title, isPinnedTaskSlot: false, isExited: true
            )
        }
    }

    private func handleInteractiveStartFailure(sessionID: UUID, error: LocalProcessError) {
        let detail = CredentialRedactor.redact("Interactive shell failed to start: \(error)")
        logger.error(detail)
        closeTab(id: sessionID)
    }

    private func buildShellEnvironmentArray(for spec: VfoxTerminalSessionSpec) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for (key, value) in paths.environment { env[key] = value }
        for key in spec.environmentRemovals { env.removeValue(forKey: key) }
        for (key, value) in spec.environmentAdditions { env[key] = value }
        return env.keys.sorted().compactMap { key in env[key].map { "\(key)=\($0)" } }
    }
}

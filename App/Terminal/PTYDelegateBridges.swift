import AppKit
import Darwin
import Foundation
import RackCore
import SwiftTerm
import os

// MARK: - TerminalViewDelegate Bridge (Zero feed(byteArray:) Re-Entrancy)

@MainActor
final class TerminalViewDelegateBridge: NSObject, TerminalViewDelegate {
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

final class LocalProcessDelegateBridge: LocalProcessDelegate, @unchecked Sendable {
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

// MARK: - Shared PTY Process-Group & Diagnostic Helpers

enum PTYProcessHelpers {
    enum SignalOutcome { case delivered, notFound, permissionDenied, otherError }

    static func signalProcessOrGroup(pid: pid_t, signal: Int32) -> SignalOutcome {
        guard pid > 0 else { return .notFound }
        if Darwin.kill(-pid, signal) == 0 { return .delivered }
        if Darwin.errno == EPERM { return .permissionDenied }
        if Darwin.kill(pid, signal) == 0 { return .delivered }
        let pidErrno = Darwin.errno
        if pidErrno == EPERM { return .permissionDenied }
        return pidErrno == ESRCH ? .notFound : .otherError
    }

    static func inspectPTYEchoDisabled(for process: LocalProcess) -> Bool {
        switch process.duplicatePrimaryDescriptor() {
        case let .success(descriptor):
            guard let fd = descriptor else { return false }
            defer { _ = Darwin.close(fd) }
            return UnsafeDarwinBridge.isPTYEchoDisabled(fileDescriptor: fd)
        case .failure:
            return false
        }
    }

    static func clampedWindowSize(from view: TerminalView) -> winsize {
        let dims = view.terminalDimensions
        return winsize(
            ws_row: UInt16(max(1, min(Int(UInt16.max), dims.rows))),
            ws_col: UInt16(max(1, min(Int(UInt16.max), dims.cols))),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
    }

    static func redactedCommandLine(for spec: InteractiveCommandSpec) -> String {
        let executableName = URL(fileURLWithPath: spec.executablePath).lastPathComponent
        return CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(([executableName] + spec.arguments).joined(separator: " ")),
            maxLength: 300
        )
    }

    static func buildInteractiveEnvironmentArray(
        paths: AppPaths,
        spec: InteractiveCommandSpec,
        sessionID: UUID
    ) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for (key, value) in paths.environment { env[key] = value }
        let brewBin = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true).path
        let brewSbin = paths.homebrewPrefixURL.appendingPathComponent("sbin", isDirectory: true).path
        var ordered = [brewBin, brewSbin]
        for part in (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        where !ordered.contains(part) { ordered.append(part) }
        env["PATH"] = ordered.joined(separator: ":")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        let pid = ProcessInfo.processInfo.processIdentifier
        env["HOMEBREW_LOCK_CONTEXT"] = "CmdRack(gui, pid=\(pid), req=\(sessionID.uuidString.lowercased()))"
        env.removeValue(forKey: "HOMEBREW_NO_SUDO")
        for key in spec.environmentRemovals { env.removeValue(forKey: key) }
        for (key, value) in spec.environmentAdditions { env[key] = value }
        return env.keys.sorted().compactMap { key in env[key].map { "\(key)=\($0)" } }
    }

    static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
    }
}

import AppKit
import Darwin
import Foundation
import SwiftTerm

/// AppKit container caching `TerminalView` instances keyed by `sessionID: UUID`.
///
/// Switching tabs toggles `isHidden`, forces `layoutSubtreeIfNeeded()`, synchronizes PTY
/// `winsize` via `LocalProcess.updateWindowSize(&winsize)` (zero `unsafe`), and restores
/// first responder without destroying scrollback buffers.
@MainActor
final class TerminalTabHostNSView: NSView {
    private struct HostedTab {
        let view: TerminalView
        let processProvider: () -> LocalProcess?
    }

    private var cachedTabs: [UUID: HostedTab] = [:]
    private(set) var activeSessionID: UUID?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func register(
        view: TerminalView,
        processProvider: @escaping () -> LocalProcess?,
        for sessionID: UUID
    ) {
        if let existing = cachedTabs[sessionID], existing.view === view {
            cachedTabs[sessionID] = HostedTab(view: view, processProvider: processProvider)
            return
        }
        if let previous = cachedTabs.removeValue(forKey: sessionID) {
            previous.view.removeFromSuperview()
        }

        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = (sessionID != activeSessionID)
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        cachedTabs[sessionID] = HostedTab(view: view, processProvider: processProvider)
    }

    func unregister(sessionID: UUID) {
        guard let removed = cachedTabs.removeValue(forKey: sessionID) else { return }
        removed.view.removeFromSuperview()
        if activeSessionID == sessionID {
            activeSessionID = nil
        }
    }

    func setActiveSession(_ sessionID: UUID, focus: Bool = true) {
        activeSessionID = sessionID
        for (id, entry) in cachedTabs {
            entry.view.isHidden = (id != sessionID)
        }
        guard let active = cachedTabs[sessionID] else { return }
        active.view.layoutSubtreeIfNeeded()
        syncWindowSize(for: active)
        if focus {
            window?.makeFirstResponder(active.view)
        }
    }

    func focusActiveTerminal() {
        guard let activeSessionID, let active = cachedTabs[activeSessionID] else { return }
        window?.makeFirstResponder(active.view)
    }

    override func layout() {
        super.layout()
        guard let activeSessionID, let active = cachedTabs[activeSessionID] else { return }
        syncWindowSize(for: active)
    }

    private func syncWindowSize(for entry: HostedTab) {
        guard let process = entry.processProvider() else { return }
        let dims = entry.view.terminalDimensions
        let rows = UInt16(max(1, min(Int(UInt16.max), dims.rows)))
        let cols = UInt16(max(1, min(Int(UInt16.max), dims.cols)))
        var size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = process.updateWindowSize(&size)
    }
}

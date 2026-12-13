import AppKit
import Foundation
import KeyboardShortcuts
import Observation
import RackCore
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleQuickLauncher = Self("toggleQuickLauncher", initial: .init(.space, modifiers: [.option]))
}

/// Borderless, non-activating floating `NSPanel` subclass for CmdRack Quick Launcher.
final class QuickLauncherPanel: NSPanel {
    var onEscape: (@MainActor () -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isFloatingPanel = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Manages the floating macOS 26 Liquid Glass Quick Launcher `NSPanel`, global hotkey registration,
/// `< 5 ms` in-memory `QuickLaunchIndex` search, native app icon caching, and `NSWorkspace` launches.
@Observable
@MainActor
final class QuickLauncherPanelController: NSObject, NSWindowDelegate {
    private static let panelWidth: CGFloat = 620
    private static let panelHeight: CGFloat = 440
    private static let maxDisplayedResults = 12

    var query = "" {
        didSet {
            selectedIndex = 0
            performSearch()
        }
    }

    private(set) var results: [QuickLaunchSearchItem] = []
    var selectedIndex = 0
    private(set) var isVisible = false
    private(set) var isHotkeyEnabled = true
    private(set) var focusRequestToken = 0

    @ObservationIgnored private let engine: QuickLaunchEngine
    @ObservationIgnored private let logger: DiagnosticsLogger
    @ObservationIgnored private var indexSnapshot = QuickLaunchIndex(apps: [], aliases: [])
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private var panel: QuickLauncherPanel?
    @ObservationIgnored private var hostingView: NSHostingView<QuickLauncherPanelView>?
    @ObservationIgnored private var displayOptionsObserver: WorkspaceNotificationObserver?
    @ObservationIgnored private var isMonitoringHotkey = false
    @ObservationIgnored private var onLaunchError: (@MainActor (any Error) -> Void)?

    var selectedItemID: QuickLaunchSearchItem.ID? {
        guard results.indices.contains(selectedIndex) else { return nil }
        return results[selectedIndex].id
    }

    init(
        engine: QuickLaunchEngine,
        logger: DiagnosticsLogger = DiagnosticsLogger(processRole: .gui, category: "quick-launcher"),
        onLaunchError: (@MainActor (any Error) -> Void)? = nil
    ) {
        self.engine = engine
        self.logger = logger
        self.onLaunchError = onLaunchError
        super.init()
    }

    // MARK: - Hotkey & Index Lifecycle

    func startMonitoringHotkey(enabled: Bool = true) {
        isHotkeyEnabled = enabled
        if !isMonitoringHotkey {
            isMonitoringHotkey = true
            KeyboardShortcuts.removeHandler(for: .toggleQuickLauncher)
            KeyboardShortcuts.onKeyUp(for: .toggleQuickLauncher) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.toggle()
                }
            }
        }
        if enabled {
            KeyboardShortcuts.enable(.toggleQuickLauncher)
        } else {
            KeyboardShortcuts.disable(.toggleQuickLauncher)
        }
    }

    func stopMonitoringHotkey() {
        hide()
        if isMonitoringHotkey {
            isMonitoringHotkey = false
            KeyboardShortcuts.removeHandler(for: .toggleQuickLauncher)
        }
    }

    func teardown() {
        stopMonitoringHotkey()
        displayOptionsObserver?.invalidate()
        displayOptionsObserver = nil
        if let existingPanel = panel {
            existingPanel.delegate = nil
            existingPanel.onEscape = nil
            existingPanel.contentView = nil
            existingPanel.close()
            panel = nil
        }
        hostingView = nil
        iconCache.removeAll()
    }

    func setHotkeyEnabled(_ enabled: Bool) {
        isHotkeyEnabled = enabled
        if enabled {
            if !isMonitoringHotkey {
                startMonitoringHotkey(enabled: true)
            } else {
                KeyboardShortcuts.enable(.toggleQuickLauncher)
            }
        } else {
            KeyboardShortcuts.disable(.toggleQuickLauncher)
            hide()
        }
    }

    func updateIndex(_ snapshot: QuickLaunchIndex) {
        indexSnapshot = snapshot
        performSearch()
    }

    func refreshIndex(rescanApplications: Bool = true) async {
        do {
            let updated = try await engine.refreshIndex(rescanApplications: rescanApplications)
            indexSnapshot = updated
            performSearch()
        } catch {
            logger.warning("QuickLauncher index refresh failed: \(error.localizedDescription())")
        }
    }

    // MARK: - Panel Visibility

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let targetPanel = ensurePanel()
        applyPanelAppearanceForReduceTransparency()
        selectedIndex = 0
        query = ""
        performSearch()
        positionPanel(targetPanel)

        isVisible = true
        focusRequestToken &+= 1
        targetPanel.makeKeyAndOrderFront(nil)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let latest = await self.engine.currentIndex()
            if latest.appCount > 0 {
                self.updateIndex(latest)
            } else {
                await self.refreshIndex(rescanApplications: true)
            }
        }
    }

    func hide() {
        guard isVisible || panel?.isVisible == true else { return }
        isVisible = false
        panel?.orderOut(nil)
    }

    // MARK: - Navigation & Launching

    func moveSelectionUp() {
        guard !results.isEmpty else { return }
        if selectedIndex > 0 {
            selectedIndex -= 1
        } else {
            selectedIndex = results.count - 1
        }
    }

    func moveSelectionDown() {
        guard !results.isEmpty else { return }
        if selectedIndex + 1 < results.count {
            selectedIndex += 1
        } else {
            selectedIndex = 0
        }
    }

    func launchSelected() {
        guard results.indices.contains(selectedIndex) else { return }
        launch(item: results[selectedIndex])
    }

    func launch(item: QuickLaunchSearchItem) {
        let appURL = URL(fileURLWithPath: item.app.path)
        hide()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                self?.logger.error(
                    "Failed to launch \(item.app.name): \(CredentialRedactor.redact(error.localizedDescription))"
                )
                self?.onLaunchError?(error)
            }
        }
    }

    func icon(for path: String) -> NSImage {
        if let cached = iconCache[path] {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 32, height: 32)
        iconCache[path] = icon
        return icon
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    // MARK: - Private Helpers

    private func performSearch() {
        results = indexSnapshot.search(query: query, limit: Self.maxDisplayedResults)
        if results.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= results.count {
            selectedIndex = 0
        }
    }

    private func ensurePanel() -> QuickLauncherPanel {
        if let existing = panel {
            return existing
        }

        let rect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        let newPanel = QuickLauncherPanel(contentRect: rect)
        newPanel.delegate = self
        newPanel.onEscape = { [weak self] in
            self?.hide()
        }

        let contentHostingView = NSHostingView(rootView: QuickLauncherPanelView(controller: self))
        contentHostingView.frame = rect
        contentHostingView.autoresizingMask = [.width, .height]
        contentHostingView.wantsLayer = true
        contentHostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView = contentHostingView

        panel = newPanel
        applyPanelAppearanceForReduceTransparency()
        installDisplayOptionsObserverIfNeeded()
        return newPanel
    }

    private func installDisplayOptionsObserverIfNeeded() {
        guard displayOptionsObserver == nil else { return }
        // Accessibility display options are posted on `NSWorkspace.shared.notificationCenter`,
        // not `NotificationCenter.default`.
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyPanelAppearanceForReduceTransparency()
            }
        }
        displayOptionsObserver = WorkspaceNotificationObserver(token: token)
    }

    private func applyPanelAppearanceForReduceTransparency() {
        guard let targetPanel = panel, let contentHostingView = hostingView else { return }
        let bounds = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        contentHostingView.removeFromSuperview()
        contentHostingView.frame = bounds
        contentHostingView.autoresizingMask = [.width, .height]

        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let opaqueContainer = NSView(frame: bounds)
            opaqueContainer.autoresizingMask = [.width, .height]
            opaqueContainer.wantsLayer = true
            opaqueContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            opaqueContainer.layer?.cornerRadius = RackRadius.panel
            opaqueContainer.layer?.cornerCurve = .continuous
            opaqueContainer.layer?.masksToBounds = true
            opaqueContainer.layer?.borderWidth = 1
            opaqueContainer.layer?.borderColor = NSColor.separatorColor.cgColor
            opaqueContainer.addSubview(contentHostingView)
            targetPanel.contentView = opaqueContainer
        } else {
            let glassView = NSGlassEffectView(frame: bounds)
            glassView.style = .regular
            glassView.cornerRadius = RackRadius.panel
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = contentHostingView
            targetPanel.contentView = glassView
        }
    }

    private func positionPanel(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen =
            NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let visibleFrame = targetScreen?.visibleFrame else {
            panel.center()
            return
        }

        let width = Self.panelWidth
        let height = Self.panelHeight
        let originX = visibleFrame.midX - (width / 2)
        let originY = visibleFrame.maxY - height - (visibleFrame.height * 0.16)
        let clampedY = max(visibleFrame.minY + 24, min(originY, visibleFrame.maxY - height - 24))
        panel.setFrame(NSRect(x: originX, y: clampedY, width: width, height: height), display: true)
    }

    // MARK: - Preview Factory

    static func previewController() -> QuickLauncherPanelController {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-preview-launcher-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths.isolated(root: tempRoot)
        let dbManager: DatabaseManager
        do {
            dbManager = try DatabaseManager(paths: paths, readonly: false)
        } catch {
            preconditionFailure("Failed to create isolated preview database: \(error)")
        }

        let engine = QuickLaunchEngine(
            paths: paths,
            stateStore: StateStore(databaseManager: dbManager),
            catalogStore: CatalogStore(databaseManager: dbManager)
        )
        let controller = QuickLauncherPanelController(engine: engine)
        let sampleApps = [
            InstalledAppRecord(
                name: "CotEditor",
                path: "/Applications/CotEditor.app",
                bundleID: "com.coteditor.CotEditor",
                version: "5.1"
            ),
            InstalledAppRecord(
                name: "Ghostty",
                path: "/Applications/Ghostty.app",
                bundleID: "com.mitchellh.ghostty",
                version: "1.1"
            ),
            InstalledAppRecord(
                name: "Safari",
                path: "/Applications/Safari.app",
                bundleID: "com.apple.Safari",
                version: "26.0"
            ),
        ]
        let sampleAliases = [
            LaunchAlias(
                alias: "ce", targetPath: "/Applications/CotEditor.app", caskToken: "coteditor", origin: .autoCask),
            LaunchAlias(alias: "gh", targetPath: "/Applications/Ghostty.app", caskToken: "ghostty", origin: .autoCask),
        ]
        controller.updateIndex(QuickLaunchIndex(apps: sampleApps, aliases: sampleAliases))
        return controller
    }
}

/// Owns an `NSWorkspace.shared.notificationCenter` observer token and unregisters it on
/// `invalidate()` or deallocation without violating Swift 6 actor isolation.
private final class WorkspaceNotificationObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var token: (any NSObjectProtocol)?

    init(token: any NSObjectProtocol) {
        self.token = token
    }

    func invalidate() {
        let removed: (any NSObjectProtocol)?
        lock.lock()
        removed = token
        token = nil
        lock.unlock()
        if let removed {
            NSWorkspace.shared.notificationCenter.removeObserver(removed)
        }
    }

    deinit {
        invalidate()
    }
}

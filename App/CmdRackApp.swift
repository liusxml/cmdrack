import AppKit
import KeyboardShortcuts
import RackCore
import SwiftUI

@MainActor
final class CmdRackAppDelegate: NSObject, NSApplicationDelegate {
    var hasActiveWriteTask: @MainActor () -> Bool = { false }
    var isWaitingForElevatedProcessExit: @MainActor () -> Bool = { false }
    var onCancelActiveTask: (@MainActor () async -> Void)?
    var onWillTerminate: (@MainActor () -> Void)?
    var onDidBecomeActive: (@MainActor () -> Void)?
    private var uiTestObservedNotifications: [Notification.Name] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["CMDRACK_UI_TEST_MODE"] == "1" {
            installUITestRomanInputSourceGuard()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
        for name in uiTestObservedNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        uiTestObservedNotifications.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func installUITestRomanInputSourceGuard() {
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSTextView.didChangeSelectionNotification,
            NSText.didBeginEditingNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleUITestInputSourceNotification(_:)),
                name: name,
                object: nil
            )
        }
        uiTestObservedNotifications = names
        applyRomanInputSourceForUITests(window: NSApp.keyWindow, textView: nil)
    }

    @objc
    private func handleUITestInputSourceNotification(_ notification: Notification) {
        applyRomanInputSourceForUITests(
            window: notification.object as? NSWindow,
            textView: notification.object as? NSTextView
        )
    }

    private func applyRomanInputSourceForUITests(window: NSWindow?, textView: NSTextView?) {
        let romanLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        let candidates: [NSTextView] = [
            textView,
            window?.firstResponder as? NSTextView,
            window?.fieldEditor(false, for: nil) as? NSTextView,
            NSApp.keyWindow?.firstResponder as? NSTextView,
            NSApp.keyWindow?.fieldEditor(false, for: nil) as? NSTextView,
        ].compactMap(\.self)

        for editor in candidates {
            var changed = false
            if editor.allowedInputSourceLocales != romanLocales {
                editor.allowedInputSourceLocales = romanLocales
                changed = true
            }
            if let context = editor.inputContext, context.allowedInputSourceLocales != romanLocales {
                context.allowedInputSourceLocales = romanLocales
                changed = true
            }
            if changed, let context = editor.inputContext {
                context.deactivate()
                context.activate()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        onDidBecomeActive?()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasActiveWriteTask() else {
            return .terminateNow
        }

        let alert = NSAlert()
        alert.alertStyle = .warning

        if isWaitingForElevatedProcessExit() {
            alert.messageText = String(
                localized: "quit.elevated_task.title",
                defaultValue: "System installer is still finishing"
            )
            alert.informativeText = String(
                localized: "quit.elevated_task.message",
                defaultValue: """
                    An elevated installation process is exiting safely. Keep CmdRack running until it finishes \
                    to avoid leaving Homebrew or /Applications in a partial state.
                    """
            )
            alert.addButton(
                withTitle: String(localized: "quit.active_task.keep_running", defaultValue: "Keep Running")
            )
            alert.addButton(
                withTitle: String(localized: "quit.active_task.quit_anyway", defaultValue: "Quit Anyway")
            )
            return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }

        alert.messageText = String(
            localized: "quit.active_task.title",
            defaultValue: "An installation task is still running"
        )
        alert.informativeText = String(
            localized: "quit.active_task.message",
            defaultValue: """
                Quitting now may leave Homebrew or vfox in an inconsistent state. \
                Wait for completion or cancel the task first.
                """
        )
        alert.addButton(
            withTitle: String(localized: "quit.active_task.keep_running", defaultValue: "Keep Running")
        )
        alert.addButton(
            withTitle: String(localized: "quit.active_task.cancel_task", defaultValue: "Cancel Task")
        )
        alert.addButton(
            withTitle: String(localized: "quit.active_task.quit_anyway", defaultValue: "Quit Anyway")
        )

        let response = alert.runModal()
        switch response {
        case .alertSecondButtonReturn:
            if let onCancelActiveTask {
                Task { @MainActor in
                    await onCancelActiveTask()
                }
            }
            return .terminateCancel
        case .alertThirdButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

@main
struct CmdRackApp: App {
    @NSApplicationDelegateAdaptor(CmdRackAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var appState = AppShellState()

    var body: some Scene {
        Window(Text(verbatim: "CmdRack"), id: "main") {
            MainShellView()
                .environment(appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
                .task {
                    bindAppDelegate()
                    await appState.startIfNeeded()
                }
        }
        .defaultSize(width: 1160, height: 760)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(appState.isUITestMode ? .disabled : .automatic)
        .commands {
            CommandGroup(after: .textEditing) {
                Divider()
                Button(String(localized: "menu.actions.find", defaultValue: "Find…")) {
                    appState.requestSearchFocus()
                }
                .keyboardShortcut("f", modifiers: .command)
            }

            CommandGroup(after: .sidebar) {
                Divider()
                Button(String(localized: "menu.actions.refresh", defaultValue: "Refresh")) {
                    appState.requestRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button(String(localized: "menu.view.toggle_inspector", defaultValue: "Toggle Inspector")) {
                    appState.toggleBrewInspector()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(appState.selectedSection != .brew)

                Button(String(localized: "menu.actions.toggle_drawer", defaultValue: "Toggle Terminal Drawer")) {
                    appState.toggleTerminalDrawer()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            }

            CommandMenu(String(localized: "menu.navigate", defaultValue: "Navigate")) {
                ForEach(SidebarSection.allCases.enumerated(), id: \.element.id) { index, section in
                    Button(section.title, systemImage: section.systemImage) {
                        appState.selectedSection = section
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }

            CommandMenu(String(localized: "menu.tools", defaultValue: "Tools")) {
                Button(String(localized: "menu.actions.cancel_task", defaultValue: "Cancel Active Task")) {
                    Task { await appState.cancelActiveTask() }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!appState.hasActiveWriteTask || appState.isWaitingForElevatedProcessExit)

                Divider()

                Button(String(localized: "menu.actions.quick_launcher", defaultValue: "Toggle Quick Launcher")) {
                    appState.toggleQuickLauncher()
                }

                Button(String(localized: "menu.actions.setup_wizard", defaultValue: "Environment Setup Wizard…")) {
                    appState.presentOnboarding()
                }
            }
        }

        MenuBarExtra(
            String("CmdRack"),
            systemImage: appState.hasActiveWriteTask ? "shippingbox.and.arrow.backward.fill" : "shippingbox.fill"
        ) {
            if let activeTask = appState.activeTask {
                Text(
                    String(
                        localized: "menubar.active_task",
                        defaultValue: "Running: \(activeTask.title)"
                    )
                )

                Button(String(localized: "menubar.cancel_task", defaultValue: "Cancel Active Task")) {
                    Task { await appState.cancelActiveTask() }
                }
                .disabled(appState.isWaitingForElevatedProcessExit)

                Divider()
            }

            Button(String(localized: "menubar.open_main", defaultValue: "Open CmdRack")) {
                NSApplication.shared.activate()
                openWindow(id: "main")
            }

            Button(String(localized: "menubar.quick_launcher", defaultValue: "Quick Launcher")) {
                appState.toggleQuickLauncher()
            }
            .globalKeyboardShortcut(.toggleQuickLauncher)

            Button(String(localized: "menubar.setup_wizard", defaultValue: "Setup Wizard…")) {
                NSApplication.shared.activate()
                openWindow(id: "main")
                appState.presentOnboarding()
            }

            SettingsLink {
                Text(String(localized: "menubar.settings", defaultValue: "Settings…"))
            }

            Divider()

            Button(String(localized: "menubar.quit", defaultValue: "Quit CmdRack")) {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }

        Settings {
            SettingsView()
                .environment(appState)
        }
    }

    private func bindAppDelegate() {
        appDelegate.hasActiveWriteTask = { [weak appState] in
            appState?.hasActiveWriteTask ?? false
        }
        appDelegate.isWaitingForElevatedProcessExit = { [weak appState] in
            appState?.isWaitingForElevatedProcessExit ?? false
        }
        appDelegate.onCancelActiveTask = { [weak appState] in
            await appState?.cancelActiveTask()
        }
        appDelegate.onWillTerminate = { [weak appState] in
            guard let appState else { return }
            appState.stopListeners()
            appState.terminalSessionManager.closeAllInteractiveTabs()
            appState.quickLauncherController.teardown()
        }
        appDelegate.onDidBecomeActive = { [weak appState] in
            appState?.handleAppDidBecomeActive()
        }
    }
}

import AppKit
import RackCore
import SwiftUI

@MainActor
final class CmdRackAppDelegate: NSObject, NSApplicationDelegate {
    var hasActiveWriteTask: @MainActor () -> Bool = { false }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasActiveWriteTask() else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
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
            withTitle: String(localized: "quit.active_task.quit_anyway", defaultValue: "Quit Anyway")
        )
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct CmdRackApp: App {
    @NSApplicationDelegateAdaptor(CmdRackAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var appState = AppState()

    var body: some Scene {
        Window("CmdRack", id: "main") {
            MainShellView()
                .environment(appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
        }
        .defaultSize(width: 1120, height: 740)
        .commands {
            CommandMenu(String(localized: "menu.navigate", defaultValue: "Navigate")) {
                ForEach(Array(SidebarSection.allCases.enumerated()), id: \.element.id) { index, section in
                    Button(section.title, systemImage: section.systemImage) {
                        appState.selectedSection = section
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
        }

        MenuBarExtra("CmdRack", systemImage: "shippingbox.fill") {
            Button(String(localized: "menubar.open_main", defaultValue: "Open CmdRack")) {
                NSApplication.shared.activate()
                openWindow(id: "main")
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
}

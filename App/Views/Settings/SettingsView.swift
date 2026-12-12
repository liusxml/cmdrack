import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleQuickLauncher = Self("toggleQuickLauncher", initial: .init(.space, modifiers: [.option]))
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        Form {
            Section(String(localized: "settings.section.interface_mode", defaultValue: "Interface Mode")) {
                Picker(
                    String(localized: "settings.view_mode.picker", defaultValue: "Configuration Level"),
                    selection: $state.viewMode
                ) {
                    Text(String(localized: "settings.view_mode.recommended", defaultValue: "Recommended"))
                        .tag(ViewMode.recommended)
                    Text(String(localized: "settings.view_mode.advanced", defaultValue: "Advanced"))
                        .tag(ViewMode.advanced)
                }
                .pickerStyle(.segmented)
            }

            Section(String(localized: "settings.section.quick_launch", defaultValue: "Quick Launch")) {
                KeyboardShortcuts.Recorder(
                    String(localized: "settings.quick_launch.shortcut", defaultValue: "Global Launcher Shortcut:"),
                    name: .toggleQuickLauncher
                )
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 300)
    }
}

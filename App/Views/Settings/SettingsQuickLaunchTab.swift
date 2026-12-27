import KeyboardShortcuts
import SwiftUI

/// Settings Tab 3: Global floating Quick Launcher shortcut configuration.
struct SettingsQuickLaunchTab: View {
    @Environment(AppShellState.self) private var appState

    var body: some View {
        Form {
            Section(String(localized: "settings.section.quick_launch", defaultValue: "Quick Launch")) {
                LabeledContent(
                    String(
                        localized: "settings.quick_launch.enable_toggle",
                        defaultValue: "Enable Global Quick Launcher Hotkey"
                    )
                ) {
                    RackAsyncToggle(
                        String(
                            localized: "settings.quick_launch.enable_toggle",
                            defaultValue: "Enable Global Quick Launcher Hotkey"
                        ),
                        isOn: appState.isQuickLaunchEnabled,
                        labelsHidden: true,
                        controlSize: .regular
                    ) { enabled in
                        appState.setQuickLaunchEnabled(enabled)
                    }
                }

                KeyboardShortcuts.Recorder(
                    String(localized: "settings.quick_launch.shortcut", defaultValue: "Global Launcher Shortcut:"),
                    name: .toggleQuickLauncher
                )

                HStack(spacing: RackSpacing.xs) {
                    Button(
                        String(localized: "settings.quick_launch.reset_shortcut", defaultValue: "Reset to ⌥Space")
                    ) {
                        KeyboardShortcuts.reset(.toggleQuickLauncher)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button {
                        appState.toggleQuickLauncher()
                    } label: {
                        Label(
                            String(localized: "settings.quick_launch.test_open", defaultValue: "Open Quick Launcher"),
                            systemImage: "bolt.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }
        }
        .formStyle(.grouped)
    }
}

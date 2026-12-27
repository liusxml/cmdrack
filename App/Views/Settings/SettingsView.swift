import RackCore
import SwiftUI

/// Native macOS Settings window composed of 4 modern SwiftUI `Tab` scenes.
///
/// Replaces soft-deprecated `.tabItem` modifiers and the fixed `600×500` frame with adaptive
/// per-tab height (`minWidth: 540, idealWidth: 580`) and zero blocking modal file panels.
struct SettingsView: View {
    @Environment(AppShellState.self) private var appState

    var body: some View {
        TabView {
            Tab(
                String(localized: "settings.tab.general", defaultValue: "General"),
                systemImage: "gearshape"
            ) {
                SettingsGeneralTab()
            }

            Tab(
                String(localized: "settings.tab.proxy", defaultValue: "Proxy"),
                systemImage: "network"
            ) {
                SettingsProxyTab()
            }

            Tab(
                String(localized: "settings.tab.quick_launch", defaultValue: "Quick Launch"),
                systemImage: "bolt.circle"
            ) {
                SettingsQuickLaunchTab()
            }

            Tab(
                String(localized: "settings.tab.diagnostics", defaultValue: "Diagnostics & Data"),
                systemImage: "stethoscope"
            ) {
                SettingsDiagnosticsTab()
            }
        }
        .frame(minWidth: 540, idealWidth: 580)
        .environment(appState)
    }
}

#Preview("Settings — Light") {
    SettingsView()
        .environment(AppShellState.preview())
        .preferredColorScheme(.light)
}

#Preview("Settings — Dark") {
    SettingsView()
        .environment(AppShellState.preview())
        .preferredColorScheme(.dark)
}

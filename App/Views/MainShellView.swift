import RackCore
import SwiftUI

struct MainShellView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        NavigationSplitView {
            List(SidebarSection.allCases, selection: $state.selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
                    .accessibilityIdentifier(section.accessibilityID)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 250)
        } detail: {
            VStack(spacing: 12) {
                Image(systemName: appState.selectedSection.systemImage)
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text(appState.selectedSection.title)
                    .font(.title2.weight(.semibold))
                Text(
                    String(
                        localized: "shell.subtitle",
                        defaultValue: "CmdRack v\(RackCoreInfo.version) — Apple Silicon macOS Native Platform"
                    )
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(appState.selectedSection.title)
        }
    }
}

#Preview {
    MainShellView()
        .environment(AppState())
}

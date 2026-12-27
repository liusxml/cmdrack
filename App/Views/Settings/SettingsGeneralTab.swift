import RackCore
import ServiceManagement
import SwiftUI

/// Settings Tab 1: Interface Mode (`Recommended` vs `Advanced`) and Startup / Onboarding controls.
struct SettingsGeneralTab: View {
    @Environment(AppShellState.self) private var appState

    @State private var selectedViewMode: UIViewMode = .recommended
    @State private var launchAtLoginEnabled = false
    @State private var launchAtLoginStatus: SMAppService.Status = .notRegistered

    var body: some View {
        Form {
            Section(String(localized: "settings.section.interface_mode", defaultValue: "Interface Mode")) {
                Picker(
                    String(localized: "settings.view_mode.picker", defaultValue: "Configuration Level"),
                    selection: $selectedViewMode
                ) {
                    Text(String(localized: "settings.view_mode.recommended", defaultValue: "Recommended"))
                        .tag(UIViewMode.recommended)
                    Text(String(localized: "settings.view_mode.advanced", defaultValue: "Advanced"))
                        .tag(UIViewMode.advanced)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("cmdrack.settings.viewMode")
                .onChange(of: selectedViewMode) { _, newValue in
                    if appState.viewMode != newValue {
                        appState.setViewMode(newValue)
                    }
                }

                Text(
                    appState.viewMode == .recommended
                        ? String(
                            localized: "settings.view_mode.recommended_desc",
                            defaultValue: "Shows curated safe defaults while hiding high-impact engine overrides."
                        )
                        : String(
                            localized: "settings.view_mode.advanced_desc",
                            defaultValue:
                                "Reveals advanced Homebrew and vfox configuration flags (HOMEBREW_NO_ASK, download concurrency, path.mode, and custom SDK paths)."
                        )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section(String(localized: "settings.section.startup", defaultValue: "Startup & Onboarding")) {
                LabeledContent(
                    String(localized: "settings.startup.launch_at_login", defaultValue: "Launch CmdRack at Login")
                ) {
                    RackAsyncToggle(
                        String(localized: "settings.startup.launch_at_login", defaultValue: "Launch CmdRack at Login"),
                        isOn: launchAtLoginEnabled,
                        labelsHidden: true,
                        controlSize: .regular
                    ) { enabled in
                        updateLaunchAtLogin(enabled)
                    }
                    .accessibilityIdentifier("cmdrack.settings.launchAtLogin")
                }

                if launchAtLoginStatus == .requiresApproval {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        message: String(
                            localized: "settings.startup.requires_approval",
                            defaultValue: "Approval required in System Settings → Login Items & Extensions."
                        ),
                        symbolName: "exclamationmark.circle.fill",
                        actionTitle: String(
                            localized: "settings.startup.open_login_items",
                            defaultValue: "Open Login Items"
                        ),
                        onAction: {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    )
                }

                Button {
                    appState.presentOnboarding()
                } label: {
                    Label(
                        String(localized: "settings.startup.rerun_onboarding", defaultValue: "Re-run Setup Wizard…"),
                        systemImage: "wand.and.stars"
                    )
                }
                .controlSize(.regular)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            selectedViewMode = appState.viewMode
            refreshLaunchAtLoginStatus()
        }
        .onChange(of: appState.viewMode) { _, newValue in
            if selectedViewMode != newValue {
                selectedViewMode = newValue
            }
        }
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginStatus = status
        launchAtLoginEnabled = (status == .enabled || status == .requiresApproval)
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            refreshLaunchAtLoginStatus()
            appState.errorCenter.present(error: error, context: "Launch at Login")
        }
    }
}

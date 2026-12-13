import AppKit
import KeyboardShortcuts
import RackCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppState.self) private var appState

    // Launch at Login (SMAppService.mainApp)
    @State private var launchAtLoginEnabled = false
    @State private var launchAtLoginStatus: SMAppService.Status = .notRegistered

    // Unified Proxy Editor (SSOT read directly from ProxySyncService)
    @State private var proxySnapshot: ProxySyncSnapshot?
    @State private var proxyMode: ProxyMode = .disabled
    @State private var manualHTTPProxy = ""
    @State private var manualHTTPSProxy = ""
    @State private var manualAllProxy = ""
    @State private var manualNoProxy = ""
    @State private var proxyValidationError: String?
    @State private var isProxyBusy = false
    @State private var proxyStatusMessage: String?

    // Diagnostics Export & Clean Managed Data
    @State private var isExportingDiagnostics = false
    @State private var exportedArchiveURL: URL?
    @State private var isCleanDataSheetPresented = false
    @State private var preserveBackupsOnClean = true
    @State private var removeShellFenceOnClean = true
    @State private var allowSymlinkTargetWriteOnClean = false
    @State private var unregisterClaudeOnClean = false
    @State private var isCleaningManagedData = false
    @State private var cleanDataResultSummary: String?

    var body: some View {
        @Bindable var state = appState

        TabView {
            generalTab(state: state)
                .tabItem {
                    Label(String(localized: "settings.tab.general", defaultValue: "General"), systemImage: "gearshape")
                }

            proxyTab
                .tabItem {
                    Label(String(localized: "settings.tab.proxy", defaultValue: "Proxy"), systemImage: "network")
                }

            quickLaunchTab(state: state)
                .tabItem {
                    Label(
                        String(localized: "settings.tab.quick_launch", defaultValue: "Quick Launch"),
                        systemImage: "bolt.circle"
                    )
                }

            diagnosticsTab
                .tabItem {
                    Label(
                        String(localized: "settings.tab.diagnostics", defaultValue: "Diagnostics & Data"),
                        systemImage: "stethoscope"
                    )
                }
        }
        .frame(width: 600, height: 500)
        .task {
            refreshLaunchAtLoginStatus()
            await loadNativeProxySnapshot()
        }
        .sheet(isPresented: $isCleanDataSheetPresented) {
            cleanManagedDataConfirmationSheet
        }
    }

    // MARK: - Tab 1: General & Interface Mode

    private func generalTab(state: AppState) -> some View {
        Form {
            Section(String(localized: "settings.section.interface_mode", defaultValue: "Interface Mode")) {
                Picker(
                    String(localized: "settings.view_mode.picker", defaultValue: "Configuration Level"),
                    selection: Binding(
                        get: { state.viewMode },
                        set: { state.setViewMode($0) }
                    )
                ) {
                    Text(String(localized: "settings.view_mode.recommended", defaultValue: "Recommended"))
                        .tag(UIViewMode.recommended)
                    Text(String(localized: "settings.view_mode.advanced", defaultValue: "Advanced"))
                        .tag(UIViewMode.advanced)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("cmdrack.settings.viewMode")

                Text(
                    state.viewMode == .recommended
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
            }

            Section(String(localized: "settings.section.startup", defaultValue: "Startup & Onboarding")) {
                Toggle(
                    String(localized: "settings.startup.launch_at_login", defaultValue: "Launch CmdRack at Login"),
                    isOn: Binding(
                        get: { launchAtLoginEnabled },
                        set: { updateLaunchAtLogin($0) }
                    )
                )
                .accessibilityIdentifier("cmdrack.settings.launchAtLogin")

                if launchAtLoginStatus == .requiresApproval {
                    HStack(spacing: 10) {
                        Label(
                            String(
                                localized: "settings.startup.requires_approval",
                                defaultValue: "Approval required in System Settings → Login Items & Extensions."
                            ),
                            systemImage: "exclamationmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)

                        Spacer()

                        Button {
                            SMAppService.openSystemSettingsLoginItems()
                        } label: {
                            Text(
                                String(
                                    localized: "settings.startup.open_login_items",
                                    defaultValue: "Open Login Items"
                                )
                            )
                            .frame(minHeight: 36)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                    }
                }

                Button {
                    appState.presentOnboarding()
                } label: {
                    Label(
                        String(localized: "settings.startup.rerun_onboarding", defaultValue: "Re-run Setup Wizard…"),
                        systemImage: "wand.and.stars"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Unified Proxy Sync (SSOT)

    private var proxyTab: some View {
        Form {
            if let snapshot = proxySnapshot,
                !snapshot.systemOverrideWarnings.isEmpty || snapshot.systemEnvTakesPriority
            {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            String(
                                localized: "settings.proxy.system_override.title",
                                defaultValue: "System-Level brew.env Override Detected"
                            ),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)

                        ForEach(snapshot.systemOverrideWarnings, id: \.self) { warning in
                            let keys =
                                warning.overridingKeys.isEmpty
                                ? "HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY=1"
                                : warning.overridingKeys.joined(separator: ", ")
                            Text("\(warning.filePath) (\(keys))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }

                        Text(
                            String(
                                localized: "settings.proxy.system_override.note",
                                defaultValue:
                                    "CmdRack never modifies system-level /etc/homebrew/brew.env. Remove or adjust those keys manually if they override your user proxy."
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            Section(String(localized: "settings.section.proxy", defaultValue: "Unified Network Proxy")) {
                Picker(
                    String(localized: "settings.proxy.mode", defaultValue: "Proxy Mode"),
                    selection: $proxyMode
                ) {
                    Text(String(localized: "settings.proxy.mode.disabled", defaultValue: "Disabled"))
                        .tag(ProxyMode.disabled)
                    Text(String(localized: "settings.proxy.mode.system", defaultValue: "System Proxy"))
                        .tag(ProxyMode.system)
                    Text(String(localized: "settings.proxy.mode.manual", defaultValue: "Manual"))
                        .tag(ProxyMode.manual)
                }
                .pickerStyle(.segmented)
                .disabled(isProxyBusy)
                .accessibilityIdentifier("cmdrack.settings.proxyMode")
                .onChange(of: proxyMode) { _, _ in
                    validateManualProxyFields()
                }

                if proxyMode == .disabled {
                    Text(
                        String(
                            localized: "settings.proxy.disabled_desc",
                            defaultValue:
                                "Clears proxy entries from user brew.env and unsets vfox proxy.url / proxy.enable."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if proxyMode == .system {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            String(
                                localized: "settings.proxy.system_desc",
                                defaultValue:
                                    "Reads macOS system proxy dynamically and injects it only into CmdRack subprocesses without writing static files."
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if let sys = proxySnapshot?.systemProxy, sys.hasAnyProxy {
                            if let http = sys.http {
                                Text("HTTP: \(http.urlString(scheme: "http"))")
                                    .font(.caption.monospaced())
                            }
                            if let https = sys.https {
                                Text("HTTPS: \(https.urlString(scheme: "http"))")
                                    .font(.caption.monospaced())
                            }
                            if let socks = sys.socks {
                                Text("SOCKS: \(socks.urlString(scheme: "socks5"))")
                                    .font(.caption.monospaced())
                            }
                        } else {
                            Text(
                                String(
                                    localized: "settings.proxy.system_none",
                                    defaultValue: "No active macOS system HTTP/HTTPS proxy detected."
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    TextField(
                        String(localized: "settings.proxy.http_label", defaultValue: "HTTP Proxy"),
                        text: $manualHTTPProxy,
                        prompt: Text("http://127.0.0.1:7890")
                    )
                    .disabled(isProxyBusy)
                    .onChange(of: manualHTTPProxy) { _, _ in validateManualProxyFields() }

                    TextField(
                        String(localized: "settings.proxy.https_label", defaultValue: "HTTPS Proxy"),
                        text: $manualHTTPSProxy,
                        prompt: Text("http://127.0.0.1:7890")
                    )
                    .disabled(isProxyBusy)
                    .onChange(of: manualHTTPSProxy) { _, _ in validateManualProxyFields() }

                    TextField(
                        String(localized: "settings.proxy.all_label", defaultValue: "All Proxy (optional)"),
                        text: $manualAllProxy,
                        prompt: Text("http://127.0.0.1:7890")
                    )
                    .disabled(isProxyBusy)
                    .onChange(of: manualAllProxy) { _, _ in validateManualProxyFields() }

                    TextField(
                        String(localized: "settings.proxy.no_proxy_label", defaultValue: "No Proxy"),
                        text: $manualNoProxy,
                        prompt: Text("localhost,127.0.0.1")
                    )
                    .disabled(isProxyBusy)

                    Text(
                        String(
                            localized: "settings.proxy.manual_note",
                            defaultValue:
                                "Writes lowercase unquoted keys to brew.env (0600 atomic replace) and syncs HTTP/HTTPS to vfox config (socks5:// is blocked)."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let validationError = proxyValidationError {
                        Label(validationError, systemImage: "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await saveAndSyncProxy() }
                    } label: {
                        Label(
                            String(localized: "settings.proxy.save_sync", defaultValue: "Save & Sync Proxy"),
                            systemImage: "checkmark.circle"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isProxyBusy || (proxyMode == .manual && proxyValidationError != nil))

                    Button {
                        Task { await testProxyConnectivity() }
                    } label: {
                        Label(
                            String(localized: "settings.proxy.test_connection", defaultValue: "Test Connection"),
                            systemImage: "network"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .disabled(isProxyBusy || (proxyMode == .manual && proxyValidationError != nil))

                    if isProxyBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let statusMessage = proxyStatusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 3: Quick Launch

    private func quickLaunchTab(state: AppState) -> some View {
        Form {
            Section(String(localized: "settings.section.quick_launch", defaultValue: "Quick Launch")) {
                Toggle(
                    String(
                        localized: "settings.quick_launch.enable_toggle",
                        defaultValue: "Enable Global Quick Launcher Hotkey"
                    ),
                    isOn: Binding(
                        get: { state.isQuickLaunchEnabled },
                        set: { state.setQuickLaunchEnabled($0) }
                    )
                )

                KeyboardShortcuts.Recorder(
                    String(localized: "settings.quick_launch.shortcut", defaultValue: "Global Launcher Shortcut:"),
                    name: .toggleQuickLauncher
                )

                HStack(spacing: 10) {
                    Button {
                        KeyboardShortcuts.reset(.toggleQuickLauncher)
                    } label: {
                        Text(String(localized: "settings.quick_launch.reset_shortcut", defaultValue: "Reset to ⌥Space"))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }

                    Button {
                        state.toggleQuickLauncher()
                    } label: {
                        Label(
                            String(localized: "settings.quick_launch.test_open", defaultValue: "Open Quick Launcher"),
                            systemImage: "bolt.circle"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 4: Diagnostics & Managed Data Cleanup

    private var diagnosticsTab: some View {
        Form {
            Section(String(localized: "settings.section.diagnostics", defaultValue: "Sanitized Diagnostics")) {
                Text(
                    String(
                        localized: "settings.diagnostics.description",
                        defaultValue:
                            "Exports recent redacted OSLog entries, mcp.jsonl audit tail, sync_state, brew config, and vfox doctor summary. Credentials and raw PTY bytes are never included."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        Task { await exportSanitizedDiagnosticArchive() }
                    } label: {
                        Label(
                            String(
                                localized: "settings.diagnostics.export_button",
                                defaultValue: "Export Sanitized Diagnostic Archive…"
                            ),
                            systemImage: "square.and.arrow.up"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isExportingDiagnostics)

                    Button {
                        openCrashReportsFolder()
                    } label: {
                        Label(
                            String(
                                localized: "settings.diagnostics.crash_reports",
                                defaultValue: "Open Crash Reports"
                            ),
                            systemImage: "folder"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }

                    if isExportingDiagnostics {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let exportedURL = exportedArchiveURL {
                    HStack(spacing: 8) {
                        Text(exportedURL.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                        } label: {
                            Text(String(localized: "common.reveal_in_finder", defaultValue: "Reveal in Finder"))
                                .frame(minHeight: 36)
                                .padding(.horizontal, 6)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }

            Section(String(localized: "settings.section.managed_data", defaultValue: "CmdRack Managed Data")) {
                Text(
                    String(
                        localized: "settings.clean_data.summary",
                        defaultValue:
                            "Removes CmdRack caches, managed shell snippets (~/.config/cmdrack/), temporary plans, audit logs, and the 4-line .zshrc fence. Never modifies /opt/homebrew, brew.env, ~/.vfox/, or your own .zshrc lines."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Button(role: .destructive) {
                    isCleanDataSheetPresented = true
                } label: {
                    Label(
                        String(
                            localized: "settings.clean_data.button",
                            defaultValue: "Clean CmdRack Managed Data…"
                        ),
                        systemImage: "trash"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .disabled(appState.hasActiveWriteTask || isCleaningManagedData)

                if let cleanSummary = cleanDataResultSummary {
                    Text(cleanSummary)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Clean Managed Data Confirmation Sheet

    private var cleanManagedDataConfirmationSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "trash.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                Text(
                    String(
                        localized: "settings.clean_data.confirm_title",
                        defaultValue: "Clean CmdRack Managed Data?"
                    )
                )
                .font(.headline)
            }

            Text(
                String(
                    localized: "settings.clean_data.confirm_detail",
                    defaultValue:
                        "This closes local SQLite databases and deletes CmdRack-managed caches, plans, logs, state, and ~/.config/cmdrack/. Your Homebrew packages, brew.env, vfox SDKs, and custom .zshrc lines remain untouched."
                )
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Toggle(
                String(
                    localized: "settings.clean_data.preserve_backups",
                    defaultValue: "Preserve pre-edit configuration backups"
                ),
                isOn: $preserveBackupsOnClean
            )

            Toggle(
                String(
                    localized: "settings.clean_data.remove_fence",
                    defaultValue: "Remove CmdRack 4-line fenced block from target .zshrc"
                ),
                isOn: $removeShellFenceOnClean
            )

            if removeShellFenceOnClean {
                Toggle(
                    String(
                        localized: "settings.clean_data.allow_symlink",
                        defaultValue: "Follow dotfiles symlink if target .zshrc is a symbolic link"
                    ),
                    isOn: $allowSymlinkTargetWriteOnClean
                )
                .padding(.leading, 18)
            }

            Toggle(
                String(
                    localized: "settings.clean_data.unregister_claude",
                    defaultValue: "Also remove 'cmdrack' entry from Claude Desktop config"
                ),
                isOn: $unregisterClaudeOnClean
            )

            Divider()

            HStack(spacing: 10) {
                Button {
                    isCleanDataSheetPresented = false
                } label: {
                    Text(String(localized: "common.cancel", defaultValue: "Cancel"))
                        .frame(minWidth: 72, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(role: .destructive) {
                    Task { await performCleanManagedData() }
                } label: {
                    Text(String(localized: "settings.clean_data.confirm_action", defaultValue: "Clean Managed Data"))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(isCleaningManagedData || appState.hasActiveWriteTask)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    // MARK: - Actions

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

    private func loadNativeProxySnapshot() async {
        do {
            let snapshot = try await appState.proxySyncService.readNativeSnapshot()
            proxySnapshot = snapshot
            proxyMode = snapshot.mode
            manualHTTPProxy = snapshot.brewEnvConfig.httpProxy ?? snapshot.effectiveConfig.httpProxy ?? ""
            manualHTTPSProxy = snapshot.brewEnvConfig.httpsProxy ?? snapshot.effectiveConfig.httpsProxy ?? ""
            manualAllProxy = snapshot.brewEnvConfig.allProxy ?? ""
            manualNoProxy = snapshot.brewEnvConfig.noProxy ?? ""
            validateManualProxyFields()
        } catch {
            appState.errorCenter.present(error, context: "Read Proxy Settings")
        }
    }

    private func validateManualProxyFields() {
        guard proxyMode == .manual else {
            proxyValidationError = nil
            return
        }

        let candidates = [manualHTTPProxy, manualHTTPSProxy, manualAllProxy]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for candidate in candidates {
            if let scheme = BrewEnvPatcher.extractScheme(from: candidate),
                scheme != "http" && scheme != "https"
            {
                proxyValidationError = RackError.proxyProtocolUnsupported(
                    scheme: scheme,
                    target: "vfox"
                ).localizedDescription()
                return
            }
        }
        proxyValidationError = nil
    }

    private func buildDisplayedProxyConfig() -> ProxyConfig {
        switch proxyMode {
        case .disabled:
            return ProxyConfig(mode: .disabled)
        case .system:
            return ProxyConfig(mode: .system)
        case .manual:
            return ProxyConfig(
                mode: .manual,
                httpProxy: Self.nonEmpty(manualHTTPProxy),
                httpsProxy: Self.nonEmpty(manualHTTPSProxy),
                allProxy: Self.nonEmpty(manualAllProxy),
                noProxy: Self.nonEmpty(manualNoProxy)
            )
        }
    }

    private func saveAndSyncProxy() async {
        validateManualProxyFields()
        guard proxyValidationError == nil else { return }

        isProxyBusy = true
        proxyStatusMessage = nil
        defer { isProxyBusy = false }

        let config = buildDisplayedProxyConfig()

        do {
            // Check executable presence directly rather than snapshot availability so transient
            // `vfox config --list` failures never skip clearing or syncing an installed vfox.
            let syncVfox = FileManager.default.isExecutableFile(atPath: appState.paths.vfoxExecutableURL.path)
            let result = try await appState.proxySyncService.apply(config, syncVfox: syncVfox)
            await loadNativeProxySnapshot()
            if result.vfoxConfigPermissionsTightened {
                proxyStatusMessage = String(
                    localized: "settings.proxy.saved_tightened",
                    defaultValue: "Proxy saved to brew.env & vfox config (0600 permissions applied)."
                )
            } else {
                proxyStatusMessage = String(
                    localized: "settings.proxy.saved",
                    defaultValue: "Proxy configuration synced."
                )
            }
        } catch {
            appState.errorCenter.present(error, context: "Save Proxy Settings")
        }
    }

    private func testProxyConnectivity() async {
        validateManualProxyFields()
        if proxyMode == .manual, let validationError = proxyValidationError {
            proxyStatusMessage = validationError
            return
        }

        isProxyBusy = true
        proxyStatusMessage = nil
        defer { isProxyBusy = false }

        let displayedProxy = buildDisplayedProxyConfig()
        let result = await appState.environmentProbeService.probeNetwork(proxyConfig: displayedProxy)
        if result.isOnline {
            proxyStatusMessage = String(
                localized: "settings.proxy.test_ok",
                defaultValue: "Connection succeeded (\(result.latencyMS) ms)."
            )
        } else {
            proxyStatusMessage =
                result.errorDetail
                ?? String(localized: "settings.proxy.test_failed", defaultValue: "Connection failed.")
        }
    }

    private func exportSanitizedDiagnosticArchive() async {
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.allowedContentTypes = [.json]
        savePanel.nameFieldStringValue = "cmdrack-diagnostics.json"

        guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else {
            return
        }

        isExportingDiagnostics = true
        defer { isExportingDiagnostics = false }

        var summaries: [String: String] = [:]

        if let syncStates = try? appState.catalogStore.listSyncStates() {
            let lines = syncStates.map { record in
                "\(record.source.rawValue): records=\(record.recordCount), fallback=\(record.schemaFallbackUsed), error=\(record.lastError ?? "none")"
            }
            summaries["sync_state"] = lines.joined(separator: "\n")
        }

        let brewConfigSpec = CommandSpec(
            executablePath: appState.paths.homebrewExecutableURL.path,
            arguments: ["config"],
            timeout: .seconds(10)
        )
        if let brewConfigOutput = try? await appState.commandRunner.run(brewConfigSpec) {
            summaries["brew_config"] = brewConfigOutput.stdoutString
        }

        let vfoxDoctorSpec = CommandSpec(
            executablePath: appState.paths.vfoxExecutableURL.path,
            arguments: ["doctor", "--json"],
            timeout: .seconds(10),
            acceptedExitCodes: [0, 1]
        )
        if let vfoxDoctorOutput = try? await appState.commandRunner.run(vfoxDoctorSpec) {
            summaries["vfox_doctor"] = vfoxDoctorOutput.stdoutString
        }

        do {
            let exported = try appState.diagnosticsLogger.exportSanitizedDiagnosticArchive(
                to: destinationURL,
                additionalSummaries: summaries
            )
            exportedArchiveURL = exported
        } catch {
            appState.errorCenter.present(error, context: "Export Sanitized Diagnostic Archive")
        }
    }

    private func openCrashReportsFolder() {
        let reportsURL = appState.paths.homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("DiagnosticReports", isDirectory: true)
        NSWorkspace.shared.open(reportsURL)
    }

    private func performCleanManagedData() async {
        isCleaningManagedData = true
        defer { isCleaningManagedData = false }

        do {
            let report = try await appState.cleanManagedData(
                preserveBackups: preserveBackupsOnClean,
                removeShellFence: removeShellFenceOnClean,
                allowShellSymlinkTargetWrite: allowSymlinkTargetWriteOnClean,
                unregisterClaudeDesktop: unregisterClaudeOnClean
            )
            isCleanDataSheetPresented = false
            cleanDataResultSummary = String(
                localized: "settings.clean_data.completed",
                defaultValue: "Removed \(report.removedPaths.count) managed path(s) safely."
            )
        } catch {
            appState.errorCenter.present(error, context: "Clean CmdRack Managed Data")
        }
    }

    private static func nonEmpty(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

#Preview {
    SettingsView()
        .environment(AppState.preview())
}

import Foundation
import RackCore
import SwiftUI

/// Settings Tab 2: Unified Network Proxy editor backed directly by `ProxySyncService` SSOT.
struct SettingsProxyTab: View {
    @Environment(AppShellState.self) private var appState

    @State private var proxySnapshot: ProxySyncSnapshot?
    @State private var hasLoadedProxySnapshot = false
    @State private var isLoadingProxySnapshot = false
    @State private var proxyLoadError: String?
    @State private var proxyMode: ProxyMode = .disabled
    @State private var manualHTTPProxy = ""
    @State private var manualHTTPSProxy = ""
    @State private var manualAllProxy = ""
    @State private var manualNoProxy = ""
    @State private var proxyValidationError: String?
    @State private var isProxyBusy = false
    @State private var proxyStatusMessage: String?

    var body: some View {
        Form {
            if let snapshot = proxySnapshot,
                !snapshot.systemOverrideWarnings.isEmpty || snapshot.systemEnvTakesPriority
            {
                Section {
                    VStack(alignment: .leading, spacing: RackSpacing.xs) {
                        HStack(spacing: RackSpacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(RackSemanticColor.warning)
                                .accessibilityHidden(true)
                            Text(
                                String(
                                    localized: "settings.proxy.system_override.title",
                                    defaultValue: "System-Level brew.env Override Detected"
                                )
                            )
                            .font(RackTypography.cardTitle)
                            .foregroundStyle(.primary)
                        }

                        ForEach(snapshot.systemOverrideWarnings, id: \.filePath) { warning in
                            let keys =
                                warning.overridingKeys.isEmpty
                                ? "HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY=1"
                                : warning.overridingKeys.joined(separator: ", ")
                            Text(verbatim: "\(warning.filePath) (\(keys))")
                                .font(RackTypography.code)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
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
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Section(String(localized: "settings.section.proxy", defaultValue: "Unified Network Proxy")) {
                if let loadError = proxyLoadError, !hasLoadedProxySnapshot {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        message: loadError,
                        actionTitle: String(localized: "error.action.retry", defaultValue: "Retry"),
                        isActionDisabled: isLoadingProxySnapshot,
                        expandsMessage: true,
                        onAction: {
                            Task { await loadNativeProxySnapshot() }
                        }
                    )
                }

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
                .disabled(!hasLoadedProxySnapshot || isLoadingProxySnapshot || isProxyBusy)
                .accessibilityIdentifier("cmdrack.settings.proxyMode")
                .onChange(of: proxyMode) { _, _ in
                    validateManualProxyFields()
                }

                proxyModeDetails

                HStack(spacing: RackSpacing.xs) {
                    Button {
                        Task { await saveAndSyncProxy() }
                    } label: {
                        Label(
                            String(localized: "settings.proxy.save_sync", defaultValue: "Save & Sync Proxy"),
                            systemImage: "checkmark.circle"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(
                        !hasLoadedProxySnapshot
                            || isLoadingProxySnapshot
                            || isProxyBusy
                            || (proxyMode == .manual && proxyValidationError != nil)
                    )

                    Button {
                        Task { await testProxyConnectivity() }
                    } label: {
                        Label(
                            String(localized: "settings.proxy.test_connection", defaultValue: "Test Connection"),
                            systemImage: "network"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(
                        !hasLoadedProxySnapshot
                            || isLoadingProxySnapshot
                            || isProxyBusy
                            || (proxyMode == .manual && proxyValidationError != nil)
                    )

                    if isLoadingProxySnapshot || isProxyBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let statusMessage = proxyStatusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await loadNativeProxySnapshot()
        }
    }

    // MARK: - Mode-Specific Controls

    @ViewBuilder
    private var proxyModeDetails: some View {
        switch proxyMode {
        case .disabled:
            Text(
                String(
                    localized: "settings.proxy.disabled_desc",
                    defaultValue:
                        "Clears proxy entries from user brew.env and unsets vfox proxy.url / proxy.enable."
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        case .system:
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                Text(
                    String(
                        localized: "settings.proxy.system_desc",
                        defaultValue:
                            "Reads macOS system proxy dynamically and injects it only into CmdRack subprocesses without writing static files."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if let sys = proxySnapshot?.systemProxy, sys.hasAnyProxy {
                    if let http = sys.http {
                        Text(verbatim: "HTTP: \(http.urlString(scheme: "http"))")
                            .font(RackTypography.code)
                            .textSelection(.enabled)
                    }
                    if let https = sys.https {
                        Text(verbatim: "HTTPS: \(https.urlString(scheme: "http"))")
                            .font(RackTypography.code)
                            .textSelection(.enabled)
                    }
                    if let socks = sys.socks {
                        Text(verbatim: "SOCKS: \(socks.urlString(scheme: "socks5"))")
                            .font(RackTypography.code)
                            .textSelection(.enabled)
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

        case .manual:
            TextField(
                String(localized: "settings.proxy.http_label", defaultValue: "HTTP Proxy"),
                text: $manualHTTPProxy,
                prompt: Text(verbatim: "http://127.0.0.1:7890")
            )
            .disabled(isProxyBusy)
            .onChange(of: manualHTTPProxy) { _, _ in validateManualProxyFields() }

            TextField(
                String(localized: "settings.proxy.https_label", defaultValue: "HTTPS Proxy"),
                text: $manualHTTPSProxy,
                prompt: Text(verbatim: "http://127.0.0.1:7890")
            )
            .disabled(isProxyBusy)
            .onChange(of: manualHTTPSProxy) { _, _ in validateManualProxyFields() }

            TextField(
                String(localized: "settings.proxy.all_label", defaultValue: "All Proxy (optional)"),
                text: $manualAllProxy,
                prompt: Text(verbatim: "http://127.0.0.1:7890")
            )
            .disabled(isProxyBusy)
            .onChange(of: manualAllProxy) { _, _ in validateManualProxyFields() }

            TextField(
                String(localized: "settings.proxy.no_proxy_label", defaultValue: "No Proxy"),
                text: $manualNoProxy,
                prompt: Text(verbatim: "localhost,127.0.0.1")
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
            .fixedSize(horizontal: false, vertical: true)

            if let validationError = proxyValidationError {
                HStack(spacing: RackSpacing.xs) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(RackSemanticColor.destructive)
                        .accessibilityHidden(true)
                    Text(validationError)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Actions

    private func loadNativeProxySnapshot() async {
        isLoadingProxySnapshot = true
        defer { isLoadingProxySnapshot = false }
        do {
            let snapshot = try await appState.proxySyncService.readNativeSnapshot()
            proxySnapshot = snapshot
            proxyMode = snapshot.mode
            manualHTTPProxy = snapshot.brewEnvConfig.httpProxy ?? snapshot.effectiveConfig.httpProxy ?? ""
            manualHTTPSProxy = snapshot.brewEnvConfig.httpsProxy ?? snapshot.effectiveConfig.httpsProxy ?? ""
            manualAllProxy = snapshot.brewEnvConfig.allProxy ?? ""
            manualNoProxy = snapshot.brewEnvConfig.noProxy ?? ""
            hasLoadedProxySnapshot = true
            proxyLoadError = nil
            validateManualProxyFields()
        } catch {
            proxyLoadError = error.localizedDescription()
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
        guard hasLoadedProxySnapshot, !isLoadingProxySnapshot else { return }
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

    private static func nonEmpty(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

import RackCore
import SwiftUI

/// Native Homebrew 7.x launchd services & raw `0600` `.env` editor sheet.
/// Owns a transient `@State private var sheetStore` so dismissal releases memory immediately.
struct BrewServicesSheet: View {
    @State private var sheetStore = BrewServicesSheetStore()
    let appState: AppShellState
    let isAppWriteTaskActive: Bool
    let onDismiss: () -> Void

    init(appState: AppShellState, isAppWriteTaskActive: Bool, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.isAppWriteTaskActive = isAppWriteTaskActive
        self.onDismiss = onDismiss
    }

    var body: some View {
        RackSheetScaffold(
            title: String(localized: "brewops.services.title", defaultValue: "Homebrew Services", table: "BrewOps"),
            subtitle: String(
                localized: "brewops.services.subtitle",
                defaultValue:
                    "Inspect launchd agents (sh.brew.*, homebrew.mxcl.*) and manage 0600 per-service .env files.",
                table: "BrewOps"
            ),
            systemImage: "gearshape.2",
            tone: .accent,
            scrollsBody: false,
            sizing: RackSheetSizing(minWidth: 680, idealWidth: 760, minHeight: 460, idealHeight: 540),
            cancel: RackSheetCancelAction(
                String(localized: "brewops.common.close", defaultValue: "Close", table: "BrewOps"),
                accessibilityID: "cmdrack.brew.servicesClose",
                action: onDismiss
            ),
            primary: nil
        ) {
            VStack(spacing: 0) {
                if let errorMessage = sheetStore.errorMessage {
                    RackInlineBanner(
                        severity: .warning,
                        style: .topStrip,
                        message: errorMessage,
                        actionTitle: String(localized: "brewops.common.retry", defaultValue: "Retry", table: "BrewOps"),
                        onAction: { Task { await sheetStore.loadServices() } }
                    )
                } else if let statusMessage = sheetStore.statusMessage {
                    RackInlineBanner(severity: .info, style: .topStrip, message: statusMessage)
                }

                if sheetStore.servicesState.isLoading && sheetStore.services.isEmpty {
                    RackLoadingStateView(
                        String(
                            localized: "brewops.services.loading",
                            defaultValue: "Scanning launchd services…",
                            table: "BrewOps"
                        )
                    )
                } else if sheetStore.services.isEmpty {
                    emptyState
                } else {
                    HSplitView {
                        serviceListPane
                            .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)
                        serviceDetailPane
                            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .secondaryFooter {
            Button {
                Task { await sheetStore.loadServices() }
            } label: {
                Label(
                    String(localized: "brewops.common.refresh", defaultValue: "Refresh", table: "BrewOps"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .disabled(sheetStore.servicesState.isLoading || sheetStore.isPerformingAction)
            .accessibilityIdentifier("cmdrack.brew.servicesRefresh")
        }
        .task {
            sheetStore.configureIfNeeded(appState: appState)
            await sheetStore.loadServices()
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            String(
                localized: "brewops.services.empty.title",
                defaultValue: "No Homebrew Services Found",
                table: "BrewOps"
            ),
            systemImage: "gearshape.2",
            description: Text(
                String(
                    localized: "brewops.services.empty.body",
                    defaultValue: "Installed Formulae with launchd plists (sh.brew.* or homebrew.mxcl.*) appear here.",
                    table: "BrewOps"
                )
            )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var serviceListPane: some View {
        List(selection: $sheetStore.selectedServiceID) {
            ForEach(sheetStore.services) { service in
                HStack(spacing: RackSpacing.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.formula)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        HStack(spacing: RackSpacing.xxs) {
                            Text(plistKindLabel(service.plistKind))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            if service.hasCustomEnv {
                                Text(verbatim: ".env")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    Spacer(minLength: RackSpacing.xxs)
                    statusBadge(for: service.status)
                }
                .padding(.vertical, 2)
                .tag(service.id)
                .accessibilityIdentifier("cmdrack.brew.serviceRow.\(service.formula)")
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private var serviceDetailPane: some View {
        if let service = sheetStore.selectedService {
            let busy = sheetStore.isPerformingAction || isAppWriteTaskActive
            ScrollView {
                VStack(alignment: .leading, spacing: RackSpacing.md) {
                    RackSectionCard(title: service.formula, systemImage: "terminal") {
                        VStack(alignment: .leading, spacing: RackSpacing.xs) {
                            HStack(spacing: RackSpacing.xs) {
                                statusBadge(for: service.status)
                                if let pid = service.pid {
                                    Text(
                                        String(
                                            localized: "brewops.services.pid",
                                            defaultValue: "PID \(pid)",
                                            table: "BrewOps"
                                        )
                                    )
                                    .font(RackTypography.code)
                                    .foregroundStyle(.secondary)
                                }
                                if let exitCode = service.exitCode {
                                    Text(
                                        String(
                                            localized: "brewops.services.exit_code",
                                            defaultValue: "exit \(exitCode)",
                                            table: "BrewOps"
                                        )
                                    )
                                    .font(RackTypography.code)
                                    .foregroundStyle(.secondary)
                                }
                            }

                            Text(service.label)
                                .font(RackTypography.code)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)

                            HStack(spacing: RackSpacing.xs) {
                                actionButton(.start, formula: service.formula, busy: busy)
                                actionButton(.stop, formula: service.formula, busy: busy)
                                actionButton(.restart, formula: service.formula, busy: busy)
                                actionButton(.run, formula: service.formula, busy: busy)
                                actionButton(.kill, formula: service.formula, busy: busy, destructive: true)
                            }
                            .padding(.top, RackSpacing.xxs)

                            Button {
                                sheetStore.copyCLICommand(action: .restart, formula: service.formula)
                            } label: {
                                Label(
                                    String(
                                        localized: "brewops.common.copy_cli",
                                        defaultValue: "Copy CLI",
                                        table: "BrewOps"
                                    ),
                                    systemImage: "doc.on.doc"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    envEditorCard(for: service)
                }
                .padding(RackSpacing.md)
            }
        } else {
            ContentUnavailableView(
                String(
                    localized: "brewops.services.select_prompt",
                    defaultValue: "Select a Service",
                    table: "BrewOps"
                ),
                systemImage: "sidebar.left"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func envEditorCard(for service: BrewLaunchdServiceRecord) -> some View {
        RackSectionCard(
            title: String(
                localized: "brewops.services.env.title", defaultValue: "Environment (.env, 0600)", table: "BrewOps"),
            systemImage: "lock.doc"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                Text(
                    String(
                        localized: "brewops.services.env.hint",
                        defaultValue:
                            "Raw KEY=VALUE lines (quotes are preserved verbatim). Saved atomically at mode 0600.",
                        table: "BrewOps"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                ForEach($sheetStore.envRows) { $row in
                    HStack(spacing: RackSpacing.xs) {
                        TextField(
                            String(
                                localized: "brewops.services.env.row_key_placeholder",
                                defaultValue: "KEY",
                                table: "BrewOps"
                            ),
                            text: $row.key
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(RackTypography.code)
                        .frame(maxWidth: 160)
                        TextField(
                            String(
                                localized: "brewops.services.env.row_value_placeholder",
                                defaultValue: "VALUE",
                                table: "BrewOps"
                            ),
                            text: $row.value
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(RackTypography.code)
                        Button {
                            sheetStore.removeEnvRow(id: row.id)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                                .rackTouchHitTarget()
                        }
                        .buttonStyle(RackPlainPressButtonStyle())
                        .accessibilityLabel(
                            String(
                                localized: "brewops.services.env.remove",
                                defaultValue: "Remove variable",
                                table: "BrewOps"
                            )
                        )
                    }
                }

                HStack(spacing: RackSpacing.xs) {
                    TextField(
                        String(
                            localized: "brewops.services.env.key_placeholder", defaultValue: "NEW_KEY", table: "BrewOps"
                        ),
                        text: $sheetStore.newEnvKey
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(RackTypography.code)
                    .frame(maxWidth: 160)
                    TextField(
                        String(
                            localized: "brewops.services.env.value_placeholder", defaultValue: "value", table: "BrewOps"
                        ),
                        text: $sheetStore.newEnvValue
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(RackTypography.code)
                    Button(String(localized: "brewops.common.add", defaultValue: "Add", table: "BrewOps")) {
                        sheetStore.addEnvRow()
                    }
                    .buttonStyle(.bordered)
                    .disabled(sheetStore.newEnvKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: RackSpacing.xs) {
                    Spacer()
                    Button(
                        String(localized: "brewops.services.env.save", defaultValue: "Save .env", table: "BrewOps")
                    ) {
                        sheetStore.saveEnv()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sheetStore.isSavingEnv)
                    .accessibilityIdentifier("cmdrack.brew.servicesSaveEnv")
                }
            }
        }
    }

    private func actionButton(
        _ action: BrewServiceAction, formula: String, busy: Bool, destructive: Bool = false
    ) -> some View {
        Button(role: destructive ? .destructive : nil) {
            Task { await sheetStore.performAction(action, for: formula) }
        } label: {
            Text(actionLabel(action))
        }
        .buttonStyle(.bordered)
        .disabled(busy)
        .accessibilityIdentifier("cmdrack.brew.serviceAction.\(action.rawValue)")
    }

    private func statusBadge(for status: BrewLaunchdServiceStatus) -> some View {
        switch status {
        case .running:
            RackStatusBadge(
                String(localized: "brewops.services.status.running", defaultValue: "Running", table: "BrewOps"),
                tone: .success, systemImage: "checkmark.circle.fill"
            )
        case .stopped:
            RackStatusBadge(
                String(localized: "brewops.services.status.stopped", defaultValue: "Stopped", table: "BrewOps"),
                tone: .neutral, systemImage: "stop.circle"
            )
        case .error:
            RackStatusBadge(
                String(localized: "brewops.services.status.error", defaultValue: "Error", table: "BrewOps"),
                tone: .destructive, systemImage: "exclamationmark.triangle.fill"
            )
        case .unloaded:
            RackStatusBadge(
                String(localized: "brewops.services.status.unloaded", defaultValue: "Unloaded", table: "BrewOps"),
                tone: .neutral, systemImage: "moon.zzz"
            )
        case .unknown:
            RackStatusBadge(
                String(localized: "brewops.services.status.unknown", defaultValue: "Unknown", table: "BrewOps"),
                tone: .warning, systemImage: "questionmark.circle"
            )
        }
    }

    private func actionLabel(_ action: BrewServiceAction) -> String {
        switch action {
        case .start: String(localized: "brewops.services.action.start", defaultValue: "Start", table: "BrewOps")
        case .stop: String(localized: "brewops.services.action.stop", defaultValue: "Stop", table: "BrewOps")
        case .restart: String(localized: "brewops.services.action.restart", defaultValue: "Restart", table: "BrewOps")
        case .run: String(localized: "brewops.services.action.run", defaultValue: "Run", table: "BrewOps")
        case .kill: String(localized: "brewops.services.action.kill", defaultValue: "Kill", table: "BrewOps")
        }
    }

    private func plistKindLabel(_ kind: BrewServicePlistKind) -> String {
        switch kind {
        case .modern: "sh.brew"
        case .legacy: "homebrew.mxcl"
        case .custom:
            String(
                localized: "brewops.services.plist_kind.custom",
                defaultValue: "Custom",
                table: "BrewOps"
            )
        }
    }
}

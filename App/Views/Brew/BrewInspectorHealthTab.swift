import RackCore
import SwiftUI

struct BrewInspectorHealthTab: View {
    let store: BrewStore
    let result: BrewSearchResult

    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            if result.record.kind != .formula || !result.isInstalled {
                Text(
                    String(
                        localized: "brew.inspector.health.unavailable",
                        defaultValue: "Linkage scan is available for installed Homebrew Formulae.",
                        table: "BrewInspector"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                switch store.selectedLinkageState {
                case .idle:
                    rescanButton
                case let .loading(previous):
                    HStack(spacing: RackSpacing.xs) {
                        ProgressView()
                            .controlSize(.small)
                        Text(
                            String(
                                localized: "brew.inspector.health.loading",
                                defaultValue: "Scanning Mach-O linkage…",
                                table: "BrewInspector"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if let previous {
                        reportView(previous)
                    }
                case let .failed(message, _):
                    RackInlineBanner(severity: .warning, style: .insetCard, message: message)
                    rescanButton
                case let .loaded(report):
                    reportView(report)
                }
            }
        }
        .onAppear {
            store.loadMachOLinkageIfNeeded(force: false)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var rescanButton: some View {
        Button {
            store.loadMachOLinkageIfNeeded(force: true)
        } label: {
            Label(
                String(localized: "brew.inspector.health.rescan", defaultValue: "Rescan", table: "BrewInspector"),
                systemImage: "arrow.clockwise"
            )
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func reportView(_ report: BrewKegLinkageReport) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            RackSectionCard(
                title: String(
                    localized: "brew.inspector.health.title",
                    defaultValue: "Mach-O Linkage",
                    table: "BrewInspector"
                ),
                systemImage: "waveform.path.ecg"
            ) {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    statusBadge(for: report)

                    Grid(alignment: .leading, horizontalSpacing: RackSpacing.md, verticalSpacing: RackSpacing.xxs) {
                        GridRow {
                            Text(
                                String(
                                    localized: "brew.inspector.health.field.binaries",
                                    defaultValue: "Mach-O Binaries",
                                    table: "BrewInspector"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Text(verbatim: "\(report.scannedBinaryCount)")
                                .font(RackTypography.code)
                        }
                        GridRow {
                            Text(
                                String(
                                    localized: "brew.inspector.health.field.system_libs",
                                    defaultValue: "System Libs",
                                    table: "BrewInspector"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Text(verbatim: "\(report.systemDylibCount)")
                                .font(RackTypography.code)
                        }
                    }

                    HStack(spacing: RackSpacing.xs) {
                        Button {
                            RackPasteboard.copy(store.formatLinkageReport(report))
                            didCopy = true
                            copyResetTask?.cancel()
                            copyResetTask = Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                guard !Task.isCancelled else { return }
                                didCopy = false
                            }
                        } label: {
                            Label(
                                didCopy
                                    ? String(
                                        localized: "brew.action.copied",
                                        defaultValue: "Copied",
                                        table: "CoreViews"
                                    )
                                    : String(
                                        localized: "brew.inspector.health.copy_report",
                                        defaultValue: "Copy Report",
                                        table: "BrewInspector"
                                    ),
                                systemImage: didCopy ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        rescanButton
                    }
                }
            }

            if !report.brokenDylibs.isEmpty {
                findingsCard(
                    title: String(
                        localized: "brew.inspector.health.broken",
                        defaultValue: "Broken Dylibs",
                        table: "BrewInspector"
                    ),
                    systemImage: "xmark.octagon.fill",
                    findings: report.brokenDylibs
                )
            }

            if !report.variableDylibs.isEmpty {
                findingsCard(
                    title: String(
                        localized: "brew.inspector.health.variable",
                        defaultValue: "Variable @rpath / @executable_path",
                        table: "BrewInspector"
                    ),
                    systemImage: "questionmark.circle.fill",
                    findings: report.variableDylibs
                )
            }

            if !report.weakMissingDylibs.isEmpty {
                findingsCard(
                    title: String(
                        localized: "brew.inspector.health.weak_missing",
                        defaultValue: "Weak Missing (Exempt)",
                        table: "BrewInspector"
                    ),
                    systemImage: "minus.circle",
                    findings: report.weakMissingDylibs
                )
            }
        }
    }

    private func statusBadge(for report: BrewKegLinkageReport) -> some View {
        if !report.brokenDylibs.isEmpty {
            return RackStatusBadge(
                String(
                    localized: "brew.inspector.health.status.broken",
                    defaultValue: "Broken Links",
                    table: "BrewInspector"
                ),
                tone: .destructive,
                systemImage: "xmark.octagon.fill"
            )
        }
        if !report.variableDylibs.isEmpty {
            return RackStatusBadge(
                String(
                    localized: "brew.inspector.health.status.variable",
                    defaultValue: "Variable @rpath",
                    table: "BrewInspector"
                ),
                tone: .warning,
                systemImage: "info.circle.fill"
            )
        }
        return RackStatusBadge(
            String(
                localized: "brew.inspector.health.status.healthy",
                defaultValue: "Healthy",
                table: "BrewInspector"
            ),
            tone: .success,
            systemImage: "checkmark.circle.fill"
        )
    }

    private func findingsCard(
        title: String,
        systemImage: String,
        findings: [MachOLinkageFinding]
    ) -> some View {
        RackSectionCard(title: "\(title) (\(findings.count))", systemImage: systemImage) {
            let text = findings.map { "\($0.command.rawValue): \($0.installName)" }.joined(separator: "\n")
            RackCodeContainer(text: text, axes: .horizontal)
        }
    }
}

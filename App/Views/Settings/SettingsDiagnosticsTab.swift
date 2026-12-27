import AppKit
import CoreTransferable
import Foundation
import RackCore
import SwiftUI
import UniformTypeIdentifiers

struct SanitizedDiagnosticArchiveFile: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { file in
            file.data
        }
    }
}

/// Settings Tab 4: Sanitized diagnostic archive export (`.fileExporter`) and managed data cleanup.
struct SettingsDiagnosticsTab: View {
    @Environment(AppShellState.self) private var appState

    @State private var isExportingDiagnostics = false
    @State private var isArchiveExporterPresented = false
    @State private var pendingArchiveFile: SanitizedDiagnosticArchiveFile?
    @State private var exportedArchiveURL: URL?

    @State private var isCleanDataSheetPresented = false
    @State private var isCleaningManagedData = false
    @State private var cleanDataResultSummary: String?

    var body: some View {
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
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: RackSpacing.xs) {
                    Button {
                        Task { await prepareAndExportDiagnosticArchive() }
                    } label: {
                        Label(
                            String(
                                localized: "settings.diagnostics.export_button",
                                defaultValue: "Export Sanitized Diagnostic Archive…"
                            ),
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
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
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    if isExportingDiagnostics {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let exportedURL = exportedArchiveURL {
                    HStack(spacing: RackSpacing.xs) {
                        Text(exportedURL.path)
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        Spacer(minLength: RackSpacing.xs)

                        Button(
                            String(localized: "common.reveal_in_finder", defaultValue: "Reveal in Finder")
                        ) {
                            NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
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
                .fixedSize(horizontal: false, vertical: true)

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
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(appState.hasActiveWriteTask || isCleaningManagedData)

                if let cleanSummary = cleanDataResultSummary {
                    HStack(spacing: RackSpacing.xs) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(RackSemanticColor.success)
                            .accessibilityHidden(true)
                        Text(cleanSummary)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fileExporter(
            isPresented: $isArchiveExporterPresented,
            item: pendingArchiveFile,
            contentTypes: [.json],
            defaultFilename: "cmdrack-diagnostics.json"
        ) { result in
            handleArchiveExportCompletion(result)
        } onCancellation: {
            pendingArchiveFile = nil
            isArchiveExporterPresented = false
        }
        .sheet(isPresented: $isCleanDataSheetPresented) {
            CleanManagedDataSheet(
                isCleaning: isCleaningManagedData,
                hasActiveWriteTask: appState.hasActiveWriteTask,
                onConfirm: { options in
                    await performCleanManagedData(options: options)
                },
                onCancel: {
                    isCleanDataSheetPresented = false
                }
            )
        }
    }

    // MARK: - Actions

    private func prepareAndExportDiagnosticArchive() async {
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

        let stagingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-diagnostics-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: stagingURL)
        }

        do {
            let writtenURL = try appState.diagnosticsLogger.exportSanitizedDiagnosticArchive(
                to: stagingURL,
                additionalSummaries: summaries
            )
            let archiveData = try Data(contentsOf: writtenURL)
            pendingArchiveFile = SanitizedDiagnosticArchiveFile(data: archiveData)
            isArchiveExporterPresented = true
        } catch {
            appState.errorCenter.present(error: error, context: "Export Sanitized Diagnostic Archive")
        }
    }

    private func handleArchiveExportCompletion(_ result: Result<URL, any Error>) {
        pendingArchiveFile = nil
        switch result {
        case let .success(destinationURL):
            exportedArchiveURL = destinationURL
        case let .failure(error):
            if (error as? CocoaError)?.code == .userCancelled {
                return
            }
            appState.errorCenter.present(error: error, context: "Export Sanitized Diagnostic Archive")
        }
    }

    private func openCrashReportsFolder() {
        let reportsURL = appState.paths.homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("DiagnosticReports", isDirectory: true)
        NSWorkspace.shared.open(reportsURL)
    }

    private func performCleanManagedData(options: CleanManagedDataOptions) async {
        isCleaningManagedData = true
        defer { isCleaningManagedData = false }

        do {
            let report = try await appState.cleanManagedData(
                preserveBackups: options.preserveBackups,
                removeShellFence: options.removeShellFence,
                allowShellSymlinkTargetWrite: options.allowSymlinkTargetWrite,
                unregisterClaudeDesktop: options.unregisterClaudeDesktop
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
}

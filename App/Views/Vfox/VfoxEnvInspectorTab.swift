import RackCore
import SwiftUI

/// `Env Inspector` tab in `SDKs · vfox`: inspects provenance-gated `vfox env --json [--full]`,
/// `include-path` (`CPATH`), and `lib-path` (`LIBRARY_PATH`), with one-click copy and
/// "Open Verified Shell Tab" launching Tab `1..8` inside `TerminalSessionManager`.
struct VfoxEnvInspectorTab: View {
    @Environment(AppShellState.self) private var appState
    @Bindable var store: VfoxEnvInspectorStore

    let pluginRow: VfoxPluginRowItem
    let selectedProjectURL: URL?

    private var installedVersions: [String] {
        pluginRow.localEntry?.installedVersions ?? []
    }

    private var effectiveVersion: String? {
        store.selectedVersion ?? pluginRow.localEntry?.activeVersion ?? installedVersions.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            controlsCard

            if let errorMessage = store.errorMessage {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: errorMessage,
                    symbolName: "shield.slash"
                )
            }

            if let statusMessage = store.statusMessage {
                RackInlineBanner(
                    severity: .success,
                    style: .insetCard,
                    message: statusMessage,
                    symbolName: "terminal"
                )
            }

            if store.isLoading {
                RackLoadingStateView(
                    String(
                        localized: "vfox.env.loading",
                        defaultValue: "Inspecting vfox environment…",
                        table: "VfoxWorkbench"
                    )
                )
            } else if let snapshot = store.snapshot {
                compilerPathsCard(snapshot)
                pathEntriesCard(snapshot)
                envVarsCard(snapshot)
            } else if store.errorMessage == nil {
                RackEmptyStateView(
                    title: String(
                        localized: "vfox.env.empty.title",
                        defaultValue: "No Environment Snapshot Yet",
                        table: "VfoxWorkbench"
                    ),
                    systemImage: "list.bullet.rectangle",
                    description: String(
                        localized: "vfox.env.empty.body",
                        defaultValue:
                            "Select Refresh to evaluate provenance-verified PATH, environment keys, CPATH, and LIBRARY_PATH.",
                        table: "VfoxWorkbench"
                    )
                )
            }
        }
        .task(
            id: [
                pluginRow.name,
                effectiveVersion ?? "",
                selectedProjectURL?.path ?? "",
                String(store.includeFullEnvironment),
            ].joined(separator: "|")
        ) {
            await store.load(
                plugin: pluginRow.name,
                version: effectiveVersion,
                workingDirectory: selectedProjectURL,
                appState: appState
            )
        }
    }

    private var controlsCard: some View {
        RackSectionCard(
            title: String(
                localized: "vfox.env.title",
                defaultValue: "Environment Inspector",
                table: "VfoxWorkbench"
            ),
            systemImage: "terminal.fill",
            subtitle: String(
                localized: "vfox.env.subtitle",
                defaultValue:
                    "Runs provenance-verified vfox env --json, include-path, and lib-path without modifying global state.",
                table: "VfoxWorkbench"
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.sm) {
                    if !installedVersions.isEmpty {
                        Picker(
                            String(
                                localized: "vfox.env.version_picker",
                                defaultValue: "Version",
                                table: "VfoxWorkbench"
                            ),
                            selection: $store.selectedVersion
                        ) {
                            Text(
                                String(
                                    localized: "vfox.env.version_active",
                                    defaultValue: "Active / Project",
                                    table: "VfoxWorkbench"
                                )
                            )
                            .tag(Optional<String>.none)
                            ForEach(installedVersions, id: \.self) { version in
                                Text(version).tag(Optional<String>.some(version))
                            }
                        }
                        .frame(maxWidth: 220)
                    }

                    Toggle(
                        String(
                            localized: "vfox.env.full_toggle",
                            defaultValue: "Include full env (--full)",
                            table: "VfoxWorkbench"
                        ),
                        isOn: $store.includeFullEnvironment
                    )
                    .toggleStyle(.checkbox)

                    Spacer(minLength: RackSpacing.xs)

                    Button {
                        Task {
                            await store.load(
                                plugin: pluginRow.name,
                                version: effectiveVersion,
                                workingDirectory: selectedProjectURL,
                                appState: appState,
                                force: true
                            )
                        }
                    } label: {
                        Label(
                            String(localized: "vfox.env.refresh", defaultValue: "Refresh", table: "VfoxWorkbench"),
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isLoading)
                    .accessibilityIdentifier("cmdrack.vfox.env.refresh")

                    Button {
                        Task {
                            await store.openVerifiedShell(
                                plugin: pluginRow.name,
                                version: effectiveVersion,
                                projectDirectory: selectedProjectURL,
                                appState: appState
                            )
                        }
                    } label: {
                        Label(
                            String(
                                localized: "vfox.env.open_shell",
                                defaultValue: "Open Verified Shell Tab",
                                table: "VfoxWorkbench"
                            ),
                            systemImage: "plus.rectangle.on.rectangle"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isOpeningShell || !appState.terminalSessionManager.canOpenInteractiveTab)
                    .accessibilityIdentifier("cmdrack.vfox.env.openShellTab")
                }

                if !store.sortedActiveSDKs.isEmpty {
                    HStack(spacing: RackSpacing.xs) {
                        ForEach(store.sortedActiveSDKs, id: \.name) { item in
                            RackStatusBadge("\(item.name)@\(item.version)", tone: .success)
                        }
                    }
                }
            }
        }
    }

    private func compilerPathsCard(_ snapshot: VfoxEnvSnapshot) -> some View {
        RackSectionCard(
            title: String(
                localized: "vfox.env.compiler_paths",
                defaultValue: "Compiler Include & Library Paths",
                table: "VfoxWorkbench"
            ),
            systemImage: "shippingbox"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                snippetRow(
                    label: "CPATH",
                    paths: snapshot.includePaths,
                    snippet: snapshot.cpathExportSnippet,
                    copyAccessibilityID: "cmdrack.vfox.env.copyCPATH"
                )
                Divider()
                snippetRow(
                    label: "LIBRARY_PATH",
                    paths: snapshot.libraryPaths,
                    snippet: snapshot.libraryPathExportSnippet,
                    copyAccessibilityID: "cmdrack.vfox.env.copyLibraryPath"
                )
            }
        }
    }

    private func snippetRow(
        label: String,
        paths: [String],
        snippet: String,
        copyAccessibilityID: String
    ) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            HStack {
                Text(label)
                    .font(.callout.weight(.semibold))
                Spacer()
                if !snippet.isEmpty {
                    Button {
                        store.copyText(snippet)
                        store.statusMessage = String(
                            localized: "vfox.env.copied_snippet",
                            defaultValue: "Copied export snippet.",
                            table: "VfoxWorkbench"
                        )
                    } label: {
                        Label(
                            String(
                                localized: "vfox.env.copy_export",
                                defaultValue: "Copy export",
                                table: "VfoxWorkbench"
                            ),
                            systemImage: "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier(copyAccessibilityID)
                }
            }

            if paths.isEmpty {
                Text(
                    String(
                        localized: "vfox.env.none_reported",
                        defaultValue: "None reported by plugin.",
                        table: "VfoxWorkbench"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text(snippet)
                    .font(RackTypography.code)
                    .textSelection(.enabled)
                    .padding(RackSpacing.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.3), in: RackRadius.controlShape)
            }
        }
    }

    private func pathEntriesCard(_ snapshot: VfoxEnvSnapshot) -> some View {
        RackSectionCard(
            title: String(localized: "vfox.env.path_entries", defaultValue: "PATH Entries", table: "VfoxWorkbench"),
            systemImage: "arrow.triangle.branch"
        ) {
            if snapshot.pathEntries.isEmpty {
                Text(
                    String(
                        localized: "vfox.env.no_path_entries",
                        defaultValue: "No extra PATH entries reported.",
                        table: "VfoxWorkbench"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    ForEach(snapshot.pathEntries, id: \.self) { entry in
                        HStack {
                            Text(entry)
                                .font(RackTypography.code)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                store.copyText(entry)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .rackTouchHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                String(
                                    localized: "vfox.env.copy_path",
                                    defaultValue: "Copy PATH",
                                    table: "VfoxWorkbench"
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    private func envVarsCard(_ snapshot: VfoxEnvSnapshot) -> some View {
        RackSectionCard(
            title: String(
                localized: "vfox.env.variables",
                defaultValue: "Environment Variables",
                table: "VfoxWorkbench"
            ),
            systemImage: "key.horizontal"
        ) {
            if store.sortedEnvEntries.isEmpty {
                Text(
                    String(
                        localized: "vfox.env.no_variables",
                        defaultValue: "No extra environment variables reported.",
                        table: "VfoxWorkbench"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    ForEach(store.sortedEnvEntries, id: \.key) { item in
                        HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xs) {
                            Text(item.key)
                                .font(RackTypography.code.weight(.semibold))
                                .frame(minWidth: 160, alignment: .leading)
                            Text(item.value)
                                .font(RackTypography.code)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer()
                        }
                    }
                }
            }
        }
    }
}

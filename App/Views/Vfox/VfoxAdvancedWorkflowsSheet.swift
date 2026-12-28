import RackCore
import SwiftUI
import UniformTypeIdentifiers

/// Sheet presenting advanced `vfox 1.1.x` workflows backed by a transient `@State` sheet store.
struct VfoxAdvancedWorkflowsSheet: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let pluginName: String
    let recentProjects: [RecentProjectRecord]

    @State private var sheetStore = VfoxMigrationSheetStore()

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "vfox.adv.title",
                defaultValue: "Advanced Workflows · \(pluginName)",
                table: "VfoxWorkbench"
            ),
            systemImage: "wrench.and.screwdriver",
            scrollsBody: true,
            sizing: RackSheetSizing(minWidth: 540, idealWidth: 600, minHeight: 400, idealHeight: 460),
            cancel: RackSheetCancelAction(
                String(localized: "common.done", defaultValue: "Done"),
                accessibilityID: "cmdrack.vfox.adv.close",
                action: { dismiss() }
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                Picker(selection: $sheetStore.activeTab) {
                    ForEach(VfoxAdvancedWorkflowTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel(
                    String(
                        localized: "vfox.adv.tabs_a11y", defaultValue: "Advanced workflow sections",
                        table: "VfoxWorkbench")
                )

                if let status = sheetStore.statusMessage {
                    RackInlineBanner(severity: .success, style: .insetCard, message: status)
                }
                if let error = sheetStore.errorMessage {
                    RackInlineBanner(severity: .warning, style: .insetCard, message: error)
                }

                switch sheetStore.activeTab {
                case .installAlias:
                    installWithAliasSection
                case .linkLocal:
                    linkLocalSection
                case .aliases:
                    aliasesSection
                case .migrate:
                    migrateSection
                }
            }
        }
        .secondaryFooter {
            Button {
                Task { await sheetStore.runEnvCleanup(appState: appState) }
            } label: {
                Label(
                    String(
                        localized: "vfox.adv.cleanup.button", defaultValue: "Run env --cleanup", table: "VfoxWorkbench"),
                    systemImage: "sparkles"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(sheetStore.isWorking)
        }
        .fileImporter(
            isPresented: $sheetStore.isManualPathImporterPresented,
            allowedContentTypes: [.folder]
        ) { result in
            sheetStore.handleManualPathImport(result)
        }
        .fileImporter(
            isPresented: $sheetStore.isDestinationImporterPresented,
            allowedContentTypes: [.folder]
        ) { result in
            sheetStore.handleDestinationImport(result)
        }
        .task {
            sheetStore.checkDetectHook(plugin: pluginName, appState: appState)
            await sheetStore.refreshAliases(plugin: pluginName, appState: appState)
        }
    }

    private var installWithAliasSection: some View {
        RackSectionCard(
            title: String(
                localized: "vfox.adv.install.title",
                defaultValue: "Install Version with Alias (--as)",
                table: "VfoxWorkbench"
            ),
            systemImage: "tag"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                TextField(
                    String(
                        localized: "vfox.adv.field.version", defaultValue: "Version (e.g. 22.14.0)",
                        table: "VfoxWorkbench"),
                    text: $sheetStore.installVersionText
                )
                .textFieldStyle(.roundedBorder)

                TextField(
                    String(localized: "vfox.adv.field.alias", defaultValue: "Alias (e.g. lts)", table: "VfoxWorkbench"),
                    text: $sheetStore.installAliasText
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    Task {
                        await sheetStore.installWithAlias(
                            plugin: pluginName,
                            appState: appState,
                            onDismissBeforePTY: { dismiss() }
                        )
                    }
                } label: {
                    Label(
                        String(
                            localized: "vfox.adv.install.action", defaultValue: "Install with Alias",
                            table: "VfoxWorkbench"),
                        systemImage: "arrow.down.circle.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    sheetStore.isWorking
                        || sheetStore.installVersionText.trimmingCharacters(in: .whitespaces).isEmpty
                        || sheetStore.installAliasText.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
        }
    }

    private var linkLocalSection: some View {
        RackSectionCard(
            title: String(localized: "vfox.adv.link.title", defaultValue: "Link Local SDK", table: "VfoxWorkbench"),
            systemImage: "link"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                switch sheetStore.detectLinkOutcome {
                case .ready:
                    RackStatusBadge(
                        String(
                            localized: "vfox.adv.link.detect_ready",
                            defaultValue: "hooks/detect.lua available",
                            table: "VfoxWorkbench"
                        ),
                        tone: .success,
                        systemImage: "checkmark.circle.fill"
                    )
                    Button {
                        Task { await sheetStore.runAutoDetectLink(plugin: pluginName, appState: appState) }
                    } label: {
                        Label(
                            String(
                                localized: "vfox.adv.link.auto_action",
                                defaultValue: "Run Auto-Detect Link",
                                table: "VfoxWorkbench"
                            ),
                            systemImage: "wand.and.stars"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sheetStore.isWorking)

                case let .requiresManualPath(_, reason):
                    RackInlineBanner(severity: .warning, style: .insetCard, message: reason)

                case nil:
                    EmptyView()
                }

                Divider()

                TextField(
                    String(
                        localized: "vfox.adv.field.version", defaultValue: "Version (e.g. 22.14.0)",
                        table: "VfoxWorkbench"),
                    text: $sheetStore.manualLinkVersionText
                )
                .textFieldStyle(.roundedBorder)

                HStack(spacing: RackSpacing.xs) {
                    TextField(
                        String(
                            localized: "vfox.adv.link.path_placeholder", defaultValue: "Local SDK folder path",
                            table: "VfoxWorkbench"),
                        text: $sheetStore.manualLinkPathText
                    )
                    .textFieldStyle(.roundedBorder)

                    Button(String(localized: "vfox.adv.choose_folder", defaultValue: "Choose…", table: "VfoxWorkbench"))
                    {
                        sheetStore.isManualPathImporterPresented = true
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    Task { await sheetStore.runManualLink(plugin: pluginName, appState: appState) }
                } label: {
                    Label(
                        String(
                            localized: "vfox.adv.link.manual_action", defaultValue: "Link Selected Folder",
                            table: "VfoxWorkbench"),
                        systemImage: "link.badge.plus"
                    )
                }
                .buttonStyle(.bordered)
                .disabled(
                    sheetStore.isWorking
                        || sheetStore.manualLinkVersionText.trimmingCharacters(in: .whitespaces).isEmpty
                        || sheetStore.manualLinkPathText.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
        }
    }

    private var aliasesSection: some View {
        RackSectionCard(
            title: String(localized: "vfox.adv.aliases.title", defaultValue: "SDK Aliases", table: "VfoxWorkbench"),
            systemImage: "tag.circle"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.xs) {
                    TextField(
                        String(
                            localized: "vfox.adv.field.alias", defaultValue: "Alias (e.g. lts)", table: "VfoxWorkbench"),
                        text: $sheetStore.aliasNameDraft
                    )
                    .textFieldStyle(.roundedBorder)
                    TextField(
                        String(
                            localized: "vfox.adv.field.version", defaultValue: "Version (e.g. 22.14.0)",
                            table: "VfoxWorkbench"),
                        text: $sheetStore.aliasVersionDraft
                    )
                    .textFieldStyle(.roundedBorder)
                    Button(String(localized: "vfox.adv.aliases.set", defaultValue: "Set", table: "VfoxWorkbench")) {
                        Task { await sheetStore.setAlias(plugin: pluginName, appState: appState) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        sheetStore.isWorking
                            || sheetStore.aliasNameDraft.trimmingCharacters(in: .whitespaces).isEmpty
                            || sheetStore.aliasVersionDraft.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                }

                let map = sheetStore.aliasesState.value ?? [:]
                if map.isEmpty {
                    Text(
                        String(
                            localized: "vfox.adv.aliases.empty", defaultValue: "No aliases configured.",
                            table: "VfoxWorkbench")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    ForEach(map.keys.sorted(), id: \.self) { aliasKey in
                        HStack {
                            Text(verbatim: "\(aliasKey) → \(map[aliasKey] ?? "")")
                                .font(RackTypography.code)
                            Spacer()
                            Button(role: .destructive) {
                                Task {
                                    await sheetStore.unsetAlias(plugin: pluginName, alias: aliasKey, appState: appState)
                                }
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.adv.aliases.unset", defaultValue: "Remove",
                                        table: "VfoxWorkbench"),
                                    systemImage: "trash"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(sheetStore.isWorking || appState.hasActiveWriteTask)
                        }
                    }
                }
            }
        }
    }

    private var migrateSection: some View {
        RackSectionCard(
            title: String(
                localized: "vfox.adv.migrate.title",
                defaultValue: "SDK Storage Migration Preflight (1.5× Space)",
                table: "VfoxWorkbench"
            ),
            systemImage: "externaldrive"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.xs) {
                    TextField(
                        String(
                            localized: "vfox.adv.migrate.dest_placeholder",
                            defaultValue: "Destination cache directory",
                            table: "VfoxWorkbench"
                        ),
                        text: $sheetStore.destinationPathText
                    )
                    .textFieldStyle(.roundedBorder)

                    Button(String(localized: "vfox.adv.choose_folder", defaultValue: "Choose…", table: "VfoxWorkbench"))
                    {
                        sheetStore.isDestinationImporterPresented = true
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    Task { await sheetStore.runMigrationPreflight(recentProjects: recentProjects, appState: appState) }
                } label: {
                    Label(
                        String(
                            localized: "vfox.adv.migrate.check",
                            defaultValue: "Run Space & Project Check",
                            table: "VfoxWorkbench"
                        ),
                        systemImage: "checkmark.shield"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(sheetStore.isWorking)

                if let preflight = sheetStore.migrationPreflight {
                    let src = ByteCountFormatter.string(
                        fromByteCount: Int64(clamping: preflight.sourceAllocatedBytes), countStyle: .file)
                    let req = ByteCountFormatter.string(
                        fromByteCount: Int64(clamping: preflight.requiredFreeBytes), countStyle: .file)
                    let avail = ByteCountFormatter.string(
                        fromByteCount: Int64(clamping: preflight.destinationAvailableBytes), countStyle: .file)
                    RackStatusBadge(
                        String(
                            localized: "vfox.adv.migrate.space_ok",
                            defaultValue: "Space OK · Source \(src), need \(req), free \(avail)",
                            table: "VfoxWorkbench"
                        ),
                        tone: .success,
                        systemImage: "checkmark.circle.fill"
                    )

                    Text(
                        String(
                            localized: "vfox.adv.migrate.cache_only_note",
                            defaultValue:
                                "Note: storage.sdkPath relocates cache/ only; $HOME/.vfox/sdks and config.yaml remain fixed.",
                            table: "VfoxWorkbench"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let command = sheetStore.migrationCommand(for: preflight) {
                        RackCodeContainer(text: command, axes: .horizontal)
                        HStack(spacing: RackSpacing.xs) {
                            Button {
                                sheetStore.copyMigrationCommand(for: preflight)
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.adv.migrate.copy_command",
                                        defaultValue: "Copy Migration Command",
                                        table: "VfoxWorkbench"
                                    ),
                                    systemImage: "doc.on.doc"
                                )
                            }
                            .buttonStyle(.bordered)
                            .disabled(sheetStore.isWorking)

                            Button {
                                Task { await sheetStore.applyMigratedSDKPath(appState: appState) }
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.adv.migrate.apply_config",
                                        defaultValue: "Apply storage.sdkPath",
                                        table: "VfoxWorkbench"
                                    ),
                                    systemImage: "checkmark.circle"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                sheetStore.isWorking || appState.hasActiveWriteTask || !preflight.hasSufficientSpace
                            )
                        }
                    }

                    ForEach(preflight.projectNotes) { note in
                        HStack {
                            Text(note.projectPath)
                                .font(RackTypography.code)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if note.status == .deferredTCCRequiresUserClick {
                                Button(
                                    String(
                                        localized: "vfox.adv.migrate.inspect_user_click",
                                        defaultValue: "Inspect Folder…",
                                        table: "VfoxWorkbench"
                                    )
                                ) {
                                    sheetStore.revealProjectExplicitly(note.projectPath)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else if note.hasDanglingVfoxLink {
                                RackStatusBadge(
                                    String(
                                        localized: "vfox.adv.migrate.dangling",
                                        defaultValue: "Re-link Needed",
                                        table: "VfoxWorkbench"
                                    ),
                                    tone: .warning,
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

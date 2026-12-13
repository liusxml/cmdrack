import AppKit
import RackCore
import SwiftUI
import UniformTypeIdentifiers

/// Unified modal sheet for adding or editing a Quick Launch short alias.
///
/// Uses `RackSheetScaffold` (`scrollsBody: false` so the discovered-app picker list never creates a
/// nested vertical `ScrollView`), non-blocking `.fileImporter` for `.app` bundles, and
/// `RackCodeContainer` for the generated Zsh function guard.
struct QuickLaunchAliasEditorSheet: View {
    @Bindable var store: QuickLaunchStore

    private var isAdding: Bool {
        store.editingAlias == nil
    }

    var body: some View {
        RackSheetScaffold(
            title: isAdding
                ? String(
                    localized: "quicklaunch.editor.add_title",
                    defaultValue: "Add Manual Short Alias",
                    table: "AuxViews"
                )
                : String(
                    localized: "quicklaunch.editor.edit_title",
                    defaultValue: "Edit Short Alias",
                    table: "AuxViews"
                ),
            subtitle: String(
                localized: "quicklaunch.editor.subtitle",
                defaultValue:
                    "Short aliases appear first in the floating Quick Launcher and optionally sync as collision-safe Zsh functions.",
                table: "AuxViews"
            ),
            systemImage: isAdding ? "plus.circle.fill" : "pencil.circle.fill",
            tone: .accent,
            scrollsBody: !isAdding,
            sizing: isAdding
                ? RackSheetSizing(minWidth: 520, idealWidth: 560, minHeight: 520)
                : RackSheetSizing(minWidth: 500, idealWidth: 540, minHeight: 340),
            cancel: RackSheetCancelAction(
                String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews")
            ) {
                store.dismissEditorSheet()
            },
            primary: RackSheetPrimaryAction(
                isAdding
                    ? String(
                        localized: "quicklaunch.editor.create_action",
                        defaultValue: "Create Alias",
                        table: "AuxViews"
                    )
                    : String(
                        localized: "quicklaunch.editor.save_action",
                        defaultValue: "Save Changes",
                        table: "AuxViews"
                    ),
                accessibilityID: "cmdrack.quicklaunch.saveAlias",
                isDisabled: !store.canSaveDraft,
                isSubmitting: store.isSaving
            ) {
                Task { await store.saveDraftAlias() }
            }
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if isAdding {
                    targetApplicationPickerSection
                } else {
                    selectedTargetSummaryCard
                }

                aliasInputSection

                Toggle(
                    String(
                        localized: "quicklaunch.editor.sync_zsh_toggle",
                        defaultValue: "Sync collision-safe Zsh function to ~/.config/cmdrack/shell.zsh",
                        table: "AuxViews"
                    ),
                    isOn: $store.draftSyncTerminalFunc
                )

                if let preview = store.generatedTerminalFunctionPreview {
                    VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                        Text(
                            String(
                                localized: "quicklaunch.editor.zsh_preview",
                                defaultValue: "Generated Zsh Function Guard",
                                table: "AuxViews"
                            )
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                        RackCodeContainer(text: preview, maxHeight: 74, axes: [.horizontal])
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $store.isAppImporterPresented,
            allowedContentTypes: [.applicationBundle]
        ) { result in
            store.handleApplicationImport(result)
        }
    }

    // MARK: - Sections

    private var aliasInputSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            Text(
                String(
                    localized: "quicklaunch.editor.alias_label",
                    defaultValue: "Short Alias",
                    table: "AuxViews"
                )
            )
            .font(RackTypography.cardTitle)

            TextField(
                String(
                    localized: "quicklaunch.editor.alias_placeholder",
                    defaultValue: "e.g. cot, gh, dg",
                    table: "AuxViews"
                ),
                text: $store.draftAliasText
            )
            .textFieldStyle(.roundedBorder)
            .font(.body.monospaced())
            .accessibilityIdentifier("cmdrack.quicklaunch.aliasField")

            if let errorText = store.validationFeedbackMessage {
                HStack(spacing: RackSpacing.xs) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(RackSemanticColor.destructive)
                        .accessibilityHidden(true)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if store.isAliasValidated && !store.normalizedDraftAlias.isEmpty {
                HStack(spacing: RackSpacing.xs) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(RackSemanticColor.success)
                        .accessibilityHidden(true)
                    Text(
                        String(
                            localized: "quicklaunch.validation.available",
                            defaultValue: "Available — no conflict with POSIX/CLI commands or existing aliases.",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.primary)
                }
            } else {
                Text(
                    String(
                        localized: "quicklaunch.editor.alias_hint",
                        defaultValue:
                            "2–16 lowercase letters, digits, '-' or '_'. Reserved POSIX/CLI names (ls, cd, git, brew, vfox…) are blocked.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var targetApplicationPickerSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(spacing: RackSpacing.xs) {
                Text(
                    String(
                        localized: "quicklaunch.editor.target_app",
                        defaultValue: "Target Application (.app)",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)

                Spacer()

                Button {
                    store.requestApplicationPicker()
                } label: {
                    Label(
                        String(
                            localized: "quicklaunch.editor.browse_app",
                            defaultValue: "Choose .app…",
                            table: "AuxViews"
                        ),
                        systemImage: "folder.badge.plus"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("cmdrack.quicklaunch.browseApp")
            }

            if store.isTargetPathValid {
                selectedTargetSummaryCard
            }

            TextField(
                String(
                    localized: "quicklaunch.editor.search_apps",
                    defaultValue: "Search discovered applications…",
                    table: "AuxViews"
                ),
                text: $store.appPickerSearchQuery
            )
            .textFieldStyle(.roundedBorder)

            discoveredAppsList
        }
    }

    private var discoveredAppsList: some View {
        Group {
            if store.filteredDiscoveredApps.isEmpty {
                Text(
                    String(
                        localized: "quicklaunch.editor.no_discovered_apps",
                        defaultValue: "No matching discovered apps. Use 'Choose .app…' to pick any bundle.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                .padding(RackSpacing.sm)
                .background(RackSurface.codeFill, in: RackRadius.controlShape)
                .overlay {
                    RackRadius.controlShape.strokeBorder(.separator, lineWidth: 0.75)
                }
            } else {
                List(store.filteredDiscoveredApps) { app in
                    let isSelected = store.draftTargetPath == app.path
                    Button {
                        store.selectDiscoveredApp(app)
                    } label: {
                        HStack(spacing: RackSpacing.xs) {
                            Image(nsImage: store.icon(for: app.path))
                                .resizable()
                                .frame(width: 24, height: 24)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(app.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: RackSpacing.xs)

                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(RackSemanticColor.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RackPlainPressButtonStyle())
                    .listRowBackground(
                        isSelected
                            ? RackSemanticColor.accent.opacity(0.14)
                            : Color.clear
                    )
                }
                .listStyle(.bordered)
                .frame(minHeight: 140, maxHeight: 190)
            }
        }
    }

    private var selectedTargetSummaryCard: some View {
        HStack(spacing: RackSpacing.xs) {
            Image(nsImage: store.icon(for: store.draftTargetPath))
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(store.draftTargetDisplayName)
                    .font(.callout.weight(.semibold))
                Text(store.draftTargetPath)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: RackSpacing.xs)
        }
        .padding(RackSpacing.sm)
        .background(.quaternary.opacity(0.35), in: RackRadius.controlShape)
    }
}

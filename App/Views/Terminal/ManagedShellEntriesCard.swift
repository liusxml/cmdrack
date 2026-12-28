import RackCore
import SwiftUI

/// Section 3: Managed environment variables & custom shell aliases editor card.
///
/// Preserves all CUJ 5 accessibility identifiers, uses `ViewThatFits` for responsive narrow-window
/// inputs, downgrades inline save buttons to `.bordered` (single prominent CTA stays in the Window
/// Toolbar), and equips each managed row with `RackAsyncToggle`, a `…` `Menu`, and `.contextMenu`.
struct ManagedShellEntriesCard: View {
    @Bindable var store: TerminalStore
    @Binding var requestedFocus: TerminalEditorFocusField?
    @FocusState private var focusedField: TerminalEditorFocusField?
    @State private var isCompactLayout = false

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "terminal.editor.title",
                defaultValue: "Managed Environment Variables & Aliases",
                table: "AuxViews"
            ),
            systemImage: "slider.horizontal.3",
            subtitle: String(
                localized: "terminal.editor.description",
                defaultValue:
                    "All entries are written safely to ~/.config/cmdrack/shell.zsh with POSIX single-quoting and verified with /bin/zsh -n before replacing the active file. Overwriting PATH, HOME, or SHELL is blocked.",
                table: "AuxViews"
            ),
            contentSpacing: RackSpacing.md,
            trailing: {
                if let validatedAt = store.syntaxValidationSucceededAt {
                    let timeText = validatedAt.formatted(date: .omitted, time: .shortened)
                    RackStatusBadge(
                        String(
                            localized: "terminal.editor.syntax_ok",
                            defaultValue: "/bin/zsh -n passed at \(timeText)",
                            table: "AuxViews"
                        ),
                        tone: .success,
                        systemImage: "checkmark.seal.fill"
                    )
                }
            }
        ) {
            envVariablesSubsection
                .id(TerminalFocusSection.environmentVariables)

            Divider()

            aliasesSubsection
                .id(TerminalFocusSection.aliases)
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 540
        } action: { compact in
            if isCompactLayout != compact {
                isCompactLayout = compact
            }
        }
        .onChange(of: requestedFocus) { _, target in
            guard let target else { return }
            focusedField = target
            requestedFocus = nil
        }
    }

    // MARK: - Environment Variables Subsection

    private var envVariablesSubsection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            HStack(spacing: RackSpacing.xs) {
                Text(
                    String(
                        localized: "terminal.env.heading",
                        defaultValue: "Environment Variables (\(store.envEntries.count))",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)

                Spacer()

                Button {
                    store.beginNewEnvEntry()
                    focusedField = .envName
                } label: {
                    Label(
                        String(
                            localized: "terminal.env.add_button",
                            defaultValue: "New Variable",
                            table: "AuxViews"
                        ),
                        systemImage: "plus"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("cmdrack.terminal.addEnv")
            }

            adaptiveInputRow(
                namePlaceholder: String(
                    localized: "terminal.env.name_placeholder",
                    defaultValue: "NAME (e.g. APP_ENV)",
                    table: "AuxViews"
                ),
                nameText: $store.envNameDraft,
                nameFieldID: "cmdrack.terminal.envNameField",
                focusTarget: .envName,
                valuePlaceholder: String(
                    localized: "terminal.env.value_placeholder",
                    defaultValue: "Value (e.g. dev)",
                    table: "AuxViews"
                ),
                valueText: $store.envValueDraft,
                valueFieldID: "cmdrack.terminal.envValueField",
                saveTitle: store.editingEnvEntryID == nil
                    ? String(localized: "terminal.env.save_button", defaultValue: "Save Env", table: "AuxViews")
                    : String(localized: "terminal.env.update_button", defaultValue: "Update", table: "AuxViews"),
                saveButtonID: "cmdrack.terminal.envSaveButton",
                canSave: store.canSaveEnvDraft,
                isEditing: store.editingEnvEntryID != nil,
                onSave: { Task { await store.saveEnvDraft() } },
                onCancelEdit: { store.beginNewEnvEntry() }
            )

            if let envError = store.envValidationMessage {
                validationErrorRow(envError, identifier: "cmdrack.terminal.envValidationError")
            }

            if store.envEntries.isEmpty {
                Text(
                    String(
                        localized: "terminal.env.empty",
                        defaultValue: "No managed environment variables yet.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, RackSpacing.xxs)
            } else {
                VStack(spacing: RackSpacing.xs) {
                    ForEach(store.envEntries) { entry in
                        ManagedShellEntryRow(
                            entry: entry,
                            renderedLine: TerminalStore.formatDisplayLine(for: entry, prefix: "export "),
                            isDisabled: store.isSavingShell,
                            onToggleEnabled: { enabled in
                                await store.setEntryEnabled(entry, enabled: enabled)
                            },
                            onEdit: {
                                store.beginEditingEnvEntry(entry)
                                focusedField = .envName
                            },
                            onCopy: {
                                RackPasteboard.copy(TerminalStore.formatDisplayLine(for: entry, prefix: "export "))
                            },
                            onDelete: {
                                Task { await store.deleteEntry(entry) }
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Aliases Subsection

    private var aliasesSubsection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            HStack(spacing: RackSpacing.xs) {
                Text(
                    String(
                        localized: "terminal.alias.heading",
                        defaultValue: "Custom Shell Aliases (\(store.aliasEntries.count))",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)

                Spacer()

                Button {
                    store.beginNewAliasEntry()
                    focusedField = .aliasName
                } label: {
                    Label(
                        String(
                            localized: "terminal.alias.add_button",
                            defaultValue: "New Alias",
                            table: "AuxViews"
                        ),
                        systemImage: "plus"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("cmdrack.terminal.addAlias")
            }

            adaptiveInputRow(
                namePlaceholder: String(
                    localized: "terminal.alias.name_placeholder",
                    defaultValue: "Alias (e.g. ll)",
                    table: "AuxViews"
                ),
                nameText: $store.aliasNameDraft,
                nameFieldID: "cmdrack.terminal.aliasNameField",
                focusTarget: .aliasName,
                valuePlaceholder: String(
                    localized: "terminal.alias.value_placeholder",
                    defaultValue: "Command (e.g. eza -la --git)",
                    table: "AuxViews"
                ),
                valueText: $store.aliasValueDraft,
                valueFieldID: "cmdrack.terminal.aliasValueField",
                saveTitle: store.editingAliasEntryID == nil
                    ? String(localized: "terminal.alias.save_button", defaultValue: "Save Alias", table: "AuxViews")
                    : String(localized: "terminal.env.update_button", defaultValue: "Update", table: "AuxViews"),
                saveButtonID: "cmdrack.terminal.aliasSaveButton",
                canSave: store.canSaveAliasDraft,
                isEditing: store.editingAliasEntryID != nil,
                onSave: { Task { await store.saveAliasDraft() } },
                onCancelEdit: { store.beginNewAliasEntry() }
            )

            if let aliasError = store.aliasValidationMessage {
                validationErrorRow(aliasError, identifier: "cmdrack.terminal.aliasValidationError")
            }

            if store.aliasEntries.isEmpty {
                Text(
                    String(
                        localized: "terminal.alias.empty",
                        defaultValue: "No managed Zsh aliases yet.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, RackSpacing.xxs)
            } else {
                VStack(spacing: RackSpacing.xs) {
                    ForEach(store.aliasEntries) { entry in
                        ManagedShellEntryRow(
                            entry: entry,
                            renderedLine: TerminalStore.formatDisplayLine(for: entry, prefix: "alias "),
                            isDisabled: store.isSavingShell,
                            onToggleEnabled: { enabled in
                                await store.setEntryEnabled(entry, enabled: enabled)
                            },
                            onEdit: {
                                store.beginEditingAliasEntry(entry)
                                focusedField = .aliasName
                            },
                            onCopy: {
                                RackPasteboard.copy(TerminalStore.formatDisplayLine(for: entry, prefix: "alias "))
                            },
                            onDelete: {
                                Task { await store.deleteEntry(entry) }
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Shared Responsive Inline Form & Validation Helpers

    private func adaptiveInputRow(
        namePlaceholder: String,
        nameText: Binding<String>,
        nameFieldID: String,
        focusTarget: TerminalEditorFocusField,
        valuePlaceholder: String,
        valueText: Binding<String>,
        valueFieldID: String,
        saveTitle: String,
        saveButtonID: String,
        canSave: Bool,
        isEditing: Bool,
        onSave: @escaping () -> Void,
        onCancelEdit: @escaping () -> Void
    ) -> some View {
        let nameField = TextField(namePlaceholder, text: nameText)
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospaced())
            .focused($focusedField, equals: focusTarget)
            .accessibilityIdentifier(nameFieldID)

        let valueField = TextField(valuePlaceholder, text: valueText)
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospaced())
            .accessibilityIdentifier(valueFieldID)

        let actionButtons = HStack(spacing: RackSpacing.xs) {
            Button(saveTitle, action: onSave)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!canSave)
                .accessibilityIdentifier(saveButtonID)

            if isEditing {
                Button(
                    String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"),
                    action: onCancelEdit
                )
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        }

        return Group {
            if isCompactLayout {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    HStack(spacing: RackSpacing.xs) {
                        nameField
                        Text(verbatim: "=")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        valueField
                    }
                    HStack {
                        Spacer()
                        actionButtons
                    }
                }
            } else {
                HStack(alignment: .center, spacing: RackSpacing.xs) {
                    nameField
                        .frame(minWidth: 150, idealWidth: 190, maxWidth: 230)
                    Text(verbatim: "=")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                    valueField
                        .frame(minWidth: 160, maxWidth: .infinity)
                    actionButtons
                }
            }
        }
    }

    private func validationErrorRow(_ message: String, identifier: String) -> some View {
        HStack(spacing: RackSpacing.xs) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(RackSemanticColor.destructive)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

private struct ManagedShellEntryRow: View {
    let entry: ShellEntry
    let renderedLine: String
    let isDisabled: Bool
    let onToggleEnabled: @MainActor (Bool) async -> Void
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: RackSpacing.sm) {
            Text(renderedLine)
                .font(RackTypography.code)
                .foregroundStyle(entry.enabled ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)

            Spacer(minLength: RackSpacing.xs)

            RackAsyncToggle(
                String(localized: "terminal.entry.enabled", defaultValue: "Enabled", table: "AuxViews"),
                isOn: entry.enabled,
                isDisabled: isDisabled,
                labelsHidden: true,
                onToggle: onToggleEnabled
            )

            Menu {
                rowActions
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .rackTouchHitTarget()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(
                String(localized: "quicklaunch.row.more_actions", defaultValue: "More Actions", table: "AuxViews")
            )
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xxs)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
        .contextMenu {
            rowActions
        }
    }

    @ViewBuilder
    private var rowActions: some View {
        Button(action: onEdit) {
            Label(
                String(localized: "terminal.entry.edit", defaultValue: "Edit Entry", table: "AuxViews"),
                systemImage: "pencil"
            )
        }
        .disabled(isDisabled)

        Button(action: onCopy) {
            Label(
                String(localized: "aux.common.copy", defaultValue: "Copy", table: "AuxViews"),
                systemImage: "doc.on.doc"
            )
        }

        Divider()

        Button(role: .destructive, action: onDelete) {
            Label(
                String(localized: "terminal.entry.delete", defaultValue: "Delete Entry", table: "AuxViews"),
                systemImage: "trash"
            )
        }
        .disabled(isDisabled)
    }
}

import AppKit
import RackCore
import SwiftUI

struct TerminalToolsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var store = TerminalStore()
    @FocusState private var focusedField: EditorFocusField?

    private enum EditorFocusField: Hashable {
        case envName
        case aliasName
    }

    var body: some View {
        VStack(spacing: 0) {
            headerChrome
            Divider()

            if let syntaxError = store.syntaxValidationError {
                syntaxErrorBanner(stderr: syntaxError)
            }
            if let errorMessage = store.errorBannerMessage {
                errorBanner(message: errorMessage)
            }
            if let statusMessage = store.statusBannerMessage {
                statusBanner(message: statusMessage)
            }

            if store.isLoading && store.scanResult == nil {
                loadingState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        startupChainDiagnosticCard
                        configPreviewCard
                        envAndAliasEditorCard
                        modernPresetsCard
                    }
                    .padding(20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await store.bind(to: appState)
        }
        .onDisappear {
            store.stopListening()
        }
        .onChange(of: appState.refreshTrigger) { _, _ in
            guard appState.selectedSection == .terminal else { return }
            Task { await store.refresh() }
        }
        .onChange(of: appState.foregroundRefreshToken) { _, _ in
            Task { await store.refresh() }
        }
        .sheet(item: $store.pendingFenceConfirmation) { pending in
            ZshrcFenceDiffSheet(store: store, pending: pending)
        }
        .sheet(item: $store.pendingPresetInstall) { pending in
            PresetInstallPlanSheet(store: store, pending: pending)
        }
    }

    // MARK: - Header Control Chrome (Liquid Glass on Chrome Only)

    private var headerChrome: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    String(
                        localized: "terminal.header.title",
                        defaultValue: "Terminal Tools & Managed Zsh",
                        table: "AuxViews"
                    )
                )
                .font(.title2.weight(.semibold))

                Text(
                    String(
                        localized: "terminal.header.subtitle",
                        defaultValue:
                            "Non-destructive Zsh startup-chain diagnostics, managed environment variables & aliases, and Homebrew CLI presets.",
                        table: "AuxViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        Task { await store.syncManagedShellNow() }
                    } label: {
                        Label(
                            String(
                                localized: "terminal.action.sync_shell",
                                defaultValue: "Sync shell.zsh",
                                table: "AuxViews"
                            ),
                            systemImage: "checkmark.shield"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isSavingShell)
                    .accessibilityIdentifier("cmdrack.terminal.save")

                    if store.scanResult?.hasManagedFence == true {
                        Button {
                            store.requestFenceConfirmation(kind: .remove)
                        } label: {
                            Label(
                                String(
                                    localized: "terminal.action.remove_fence",
                                    defaultValue: "Remove .zshrc Fence",
                                    table: "AuxViews"
                                ),
                                systemImage: "minus.circle"
                            )
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(TerminalChromePill(reduceTransparency: reduceTransparency))
                        .accessibilityIdentifier("cmdrack.terminal.removeFence")
                    } else {
                        Button {
                            store.requestFenceConfirmation(kind: .apply)
                        } label: {
                            Label(
                                String(
                                    localized: "terminal.action.apply_fence",
                                    defaultValue: "Apply .zshrc Fence",
                                    table: "AuxViews"
                                ),
                                systemImage: "plus.rectangle.on.rectangle"
                            )
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(TerminalChromePill(reduceTransparency: reduceTransparency))
                        .accessibilityIdentifier("cmdrack.terminal.applyFence")
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Banners & Loading State

    private func syntaxErrorBanner(stderr: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    String(
                        localized: "terminal.syntax_error.title",
                        defaultValue: "/bin/zsh -n syntax validation failed — existing shell.zsh was kept untouched.",
                        table: "AuxViews"
                    )
                )
                .font(.callout.weight(.semibold))
                Text(stderr)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button {
                store.dismissSyntaxError()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.red.opacity(0.12))
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button {
                Task { await store.refresh() }
            } label: {
                Text(String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.red.opacity(0.1))
    }

    private func statusBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            if let backupURL = store.lastBackupURL {
                Button {
                    store.revealInFinder(path: backupURL.path)
                } label: {
                    Text(
                        String(
                            localized: "terminal.action.reveal_backup",
                            defaultValue: "Reveal Backup",
                            table: "AuxViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }
            Button {
                store.dismissStatusBanner()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(.green.opacity(0.1))
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(
                String(
                    localized: "terminal.loading",
                    defaultValue: "Scanning Zsh startup chain and managed shell configuration…",
                    table: "AuxViews"
                )
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Section 1: Zsh Startup-Chain Order Diagnostic Card

    private var startupChainDiagnosticCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(
                    String(
                        localized: "terminal.chain.title",
                        defaultValue: "Zsh Startup Chain Diagnostics",
                        table: "AuxViews"
                    ),
                    systemImage: "arrow.triangle.branch"
                )
                .font(.headline)

                Spacer()

                if let scan = store.scanResult {
                    initOrderBadge(for: scan.initOrderStatus)
                    fenceStatusBadge(hasFence: scan.hasManagedFence)
                }
            }

            if let scan = store.scanResult {
                // Visual .zshenv -> .zprofile -> .zshrc pipeline
                HStack(spacing: 8) {
                    ForEach(Array(scan.files.enumerated()), id: \.element.role) { index, snapshot in
                        if index > 0 {
                            Image(systemName: "arrow.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        startupFileChip(snapshot: snapshot)
                    }
                }

                Text(initOrderExplanation(for: scan.initOrderStatus))
                    .font(.callout)
                    .foregroundStyle(scan.initOrderStatus == .optimal ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)

                if !scan.brewShellenvLocations.isEmpty || !scan.vfoxActivateLocations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(
                            Array(scan.brewShellenvLocations.enumerated()),
                            id: \.offset
                        ) { _, ref in
                            lineReferenceRow(
                                label: "brew shellenv",
                                reference: ref,
                                tint: ref.isConditionalGuard ? .green : .blue
                            )
                        }
                        ForEach(
                            Array(scan.vfoxActivateLocations.enumerated()),
                            id: \.offset
                        ) { _, ref in
                            lineReferenceRow(
                                label: "vfox activate zsh",
                                reference: ref,
                                tint: .purple
                            )
                        }
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if !scan.conflicts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            String(
                                localized: "terminal.chain.conflicts_title",
                                defaultValue: "Conflicting Version Managers Detected (\(scan.conflicts.count))",
                                table: "AuxViews"
                            ),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)

                        ForEach(Array(scan.conflicts.enumerated()), id: \.offset) { _, conflict in
                            HStack(alignment: .top, spacing: 8) {
                                Text(conflict.manager)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.orange.opacity(0.18), in: Capsule())

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(conflict.fileRole.filename):\(conflict.lineNumber)")
                                        .font(.caption.monospaced().weight(.medium))
                                    Text(conflict.lineSnippet)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                            }
                        }
                    }
                    .padding(10)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if !scan.dynamicExportNames.isEmpty {
                    let names = scan.dynamicExportNames.joined(separator: ", ")
                    Label(
                        String(
                            localized: "terminal.chain.dynamic_exports",
                            defaultValue: "Dynamic export expressions detected (verify in Settings): \(names)",
                            table: "AuxViews"
                        ),
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func startupFileChip(snapshot: ZshStartupFileSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: snapshot.exists ? "doc.text.fill" : "doc.dashed")
                    .font(.caption)
                    .foregroundStyle(snapshot.exists ? Color.accentColor : Color.secondary)
                Text(snapshot.role.filename)
                    .font(.callout.monospaced().weight(.semibold))
                if snapshot.isSymlink {
                    Text(String(localized: "terminal.chain.symlink_badge", defaultValue: "Symlink", table: "AuxViews"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.orange.opacity(0.16), in: Capsule())
                }
            }
            Text(
                snapshot.exists
                    ? String(
                        localized: "terminal.chain.lines_count",
                        defaultValue: "\(snapshot.lineCount) lines",
                        table: "AuxViews"
                    )
                    : String(localized: "terminal.chain.not_found", defaultValue: "Not present", table: "AuxViews")
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func lineReferenceRow(label: String, reference: ShellLineReference, tint: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tint.opacity(0.14), in: Capsule())
            Text("\(reference.fileRole.filename):\(reference.lineNumber)")
                .font(.caption.monospaced().weight(.medium))
            Text(reference.lineContent)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
        }
    }

    private func initOrderBadge(for status: ShellInitOrderStatus) -> some View {
        let isOK = (status == .optimal)
        let title: String =
            switch status {
            case .optimal:
                String(localized: "terminal.order.optimal", defaultValue: "Order Optimal", table: "AuxViews")
            case .outOfOrder:
                String(localized: "terminal.order.out_of_order", defaultValue: "Out of Order", table: "AuxViews")
            case .missingBrew:
                String(localized: "terminal.order.missing_brew", defaultValue: "Missing brew", table: "AuxViews")
            case .missingVfox:
                String(localized: "terminal.order.missing_vfox", defaultValue: "Missing vfox", table: "AuxViews")
            case .bothMissing:
                String(localized: "terminal.order.both_missing", defaultValue: "Not Initialized", table: "AuxViews")
            }

        return Label(title, systemImage: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(isOK ? .green : .orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background((isOK ? Color.green : Color.orange).opacity(0.14), in: Capsule())
    }

    private func fenceStatusBadge(hasFence: Bool) -> some View {
        Text(
            hasFence
                ? String(localized: "terminal.fence.active", defaultValue: "Fence Active", table: "AuxViews")
                : String(localized: "terminal.fence.inactive", defaultValue: "Fence Not Installed", table: "AuxViews")
        )
        .font(.caption.weight(.medium))
        .foregroundStyle(hasFence ? Color.accentColor : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            (hasFence ? Color.accentColor : Color.secondary).opacity(0.14),
            in: Capsule()
        )
    }

    private func initOrderExplanation(for status: ShellInitOrderStatus) -> String {
        switch status {
        case .optimal:
            String(
                localized: "terminal.order.desc.optimal",
                defaultValue:
                    "Homebrew shellenv runs before vfox activate zsh, keeping vfox SDK shims ahead on PATH.",
                table: "AuxViews"
            )
        case .outOfOrder:
            String(
                localized: "terminal.order.desc.out_of_order",
                defaultValue:
                    "brew shellenv appears after vfox activate zsh without a PATH guard and may shadow vfox language shims.",
                table: "AuxViews"
            )
        case .missingBrew:
            String(
                localized: "terminal.order.desc.missing_brew",
                defaultValue:
                    "No brew shellenv hook was found in your Zsh startup files. Apply the CmdRack fence to initialize Homebrew safely.",
                table: "AuxViews"
            )
        case .missingVfox:
            String(
                localized: "terminal.order.desc.missing_vfox",
                defaultValue:
                    "No vfox activate zsh hook was found in your Zsh startup files. Apply the CmdRack fence to activate vfox automatically.",
                table: "AuxViews"
            )
        case .bothMissing:
            String(
                localized: "terminal.order.desc.both_missing",
                defaultValue:
                    "Neither brew shellenv nor vfox activate zsh was found. Apply the 4-line CmdRack fence to source ~/.config/cmdrack/shell.zsh safely.",
                table: "AuxViews"
            )
        }
    }

    // MARK: - Section 2: Read-Only .zshrc & Managed shell.zsh Preview Tabs

    private var configPreviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label(
                    String(
                        localized: "terminal.preview.title",
                        defaultValue: "Read-Only Shell Preview",
                        table: "AuxViews"
                    ),
                    systemImage: "doc.plaintext"
                )
                .font(.headline)

                Picker(
                    String(localized: "terminal.preview.picker", defaultValue: "Preview File", table: "AuxViews"),
                    selection: $store.selectedPreviewTab
                ) {
                    ForEach(TerminalPreviewTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
                .accessibilityIdentifier("cmdrack.terminal.preview")

                Spacer()

                Button {
                    store.copyCurrentPreviewContent()
                } label: {
                    Label(
                        String(localized: "aux.common.copy", defaultValue: "Copy", table: "AuxViews"),
                        systemImage: "doc.on.doc"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)

                Button {
                    let target =
                        store.selectedPreviewTab == .zshrc ? store.targetZshrcPath : store.managedShellPath
                    store.revealInFinder(path: target)
                } label: {
                    Label(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        ),
                        systemImage: "folder"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                Text(store.selectedPreviewTab == .zshrc ? store.targetZshrcPath : store.managedShellPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                if store.selectedPreviewTab == .managedShell && store.managedShellHasPendingChanges {
                    Text(
                        String(
                            localized: "terminal.preview.pending_sync",
                            defaultValue: "Pending Sync",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.orange.opacity(0.14), in: Capsule())
                }
            }

            let previewText: String =
                switch store.selectedPreviewTab {
                case .zshrc:
                    store.scanResult?.targetZshrcPreview ?? ""
                case .managedShell:
                    store.managedShellPreview
                }

            ScrollView([.vertical, .horizontal]) {
                if previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(
                        String(
                            localized: "terminal.preview.empty",
                            defaultValue: "(File does not exist or is currently empty.)",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(previewText)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(height: 170)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.75)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Section 3: Environment Variables & Aliases Editor

    private var envAndAliasEditorCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Label(
                    String(
                        localized: "terminal.editor.title",
                        defaultValue: "Managed Environment Variables & Aliases",
                        table: "AuxViews"
                    ),
                    systemImage: "slider.horizontal.3"
                )
                .font(.headline)

                Spacer()

                if let validatedAt = store.syntaxValidationSucceededAt {
                    let timeText = validatedAt.formatted(date: .omitted, time: .shortened)
                    Label(
                        String(
                            localized: "terminal.editor.syntax_ok",
                            defaultValue: "/bin/zsh -n passed at \(timeText)",
                            table: "AuxViews"
                        ),
                        systemImage: "checkmark.seal.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.green)
                }
            }

            Text(
                String(
                    localized: "terminal.editor.description",
                    defaultValue:
                        "All entries are written safely to ~/.config/cmdrack/shell.zsh with POSIX single-quoting and verified with /bin/zsh -n before replacing the active file. Overwriting PATH, HOME, or SHELL is blocked.",
                    table: "AuxViews"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            // Environment Variables Subsection
            envVariablesSubsection

            Divider()

            // Aliases Subsection
            aliasesSubsection
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var envVariablesSubsection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    String(
                        localized: "terminal.env.heading",
                        defaultValue: "Environment Variables (\(store.envEntries.count))",
                        table: "AuxViews"
                    )
                )
                .font(.subheadline.weight(.semibold))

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
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.terminal.addEnv")
            }

            HStack(alignment: .center, spacing: 8) {
                TextField(
                    String(
                        localized: "terminal.env.name_placeholder",
                        defaultValue: "NAME (e.g. APP_ENV)",
                        table: "AuxViews"
                    ),
                    text: $store.envNameDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .frame(width: 210)
                .focused($focusedField, equals: .envName)
                .accessibilityIdentifier("cmdrack.terminal.envNameField")

                Text("=")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)

                TextField(
                    String(
                        localized: "terminal.env.value_placeholder",
                        defaultValue: "Value (e.g. dev)",
                        table: "AuxViews"
                    ),
                    text: $store.envValueDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .accessibilityIdentifier("cmdrack.terminal.envValueField")

                Button {
                    Task { await store.saveEnvDraft() }
                } label: {
                    Text(
                        store.editingEnvEntryID == nil
                            ? String(localized: "terminal.env.save_button", defaultValue: "Save Env", table: "AuxViews")
                            : String(
                                localized: "terminal.env.update_button",
                                defaultValue: "Update",
                                table: "AuxViews"
                            )
                    )
                    .frame(minWidth: 84, minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canSaveEnvDraft)
                .accessibilityIdentifier("cmdrack.terminal.envSaveButton")

                if store.editingEnvEntryID != nil {
                    Button {
                        store.beginNewEnvEntry()
                    } label: {
                        Text(String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let envError = store.envValidationMessage {
                Label(envError, systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("cmdrack.terminal.envValidationError")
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
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 6) {
                    ForEach(store.envEntries) { entry in
                        shellEntryRow(
                            entry: entry,
                            prefix: "export ",
                            onEdit: {
                                store.beginEditingEnvEntry(entry)
                                focusedField = .envName
                            }
                        )
                    }
                }
            }
        }
    }

    private var aliasesSubsection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    String(
                        localized: "terminal.alias.heading",
                        defaultValue: "Custom Shell Aliases (\(store.aliasEntries.count))",
                        table: "AuxViews"
                    )
                )
                .font(.subheadline.weight(.semibold))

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
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.terminal.addAlias")
            }

            HStack(alignment: .center, spacing: 8) {
                TextField(
                    String(
                        localized: "terminal.alias.name_placeholder",
                        defaultValue: "Alias (e.g. ll)",
                        table: "AuxViews"
                    ),
                    text: $store.aliasNameDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .frame(width: 210)
                .focused($focusedField, equals: .aliasName)
                .accessibilityIdentifier("cmdrack.terminal.aliasNameField")

                Text("=")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)

                TextField(
                    String(
                        localized: "terminal.alias.value_placeholder",
                        defaultValue: "Command (e.g. eza -la --git)",
                        table: "AuxViews"
                    ),
                    text: $store.aliasValueDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .accessibilityIdentifier("cmdrack.terminal.aliasValueField")

                Button {
                    Task { await store.saveAliasDraft() }
                } label: {
                    Text(
                        store.editingAliasEntryID == nil
                            ? String(
                                localized: "terminal.alias.save_button",
                                defaultValue: "Save Alias",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "terminal.env.update_button",
                                defaultValue: "Update",
                                table: "AuxViews"
                            )
                    )
                    .frame(minWidth: 84, minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canSaveAliasDraft)
                .accessibilityIdentifier("cmdrack.terminal.aliasSaveButton")

                if store.editingAliasEntryID != nil {
                    Button {
                        store.beginNewAliasEntry()
                    } label: {
                        Text(String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let aliasError = store.aliasValidationMessage {
                Label(aliasError, systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("cmdrack.terminal.aliasValidationError")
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
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 6) {
                    ForEach(store.aliasEntries) { entry in
                        shellEntryRow(
                            entry: entry,
                            prefix: "alias ",
                            onEdit: {
                                store.beginEditingAliasEntry(entry)
                                focusedField = .aliasName
                            }
                        )
                    }
                }
            }
        }
    }

    private func shellEntryRow(entry: ShellEntry, prefix: String, onEdit: @escaping () -> Void) -> some View {
        let renderedLine = CredentialRedactor.redact(
            "\(prefix)\(entry.name)=\(ShellConfigStore.posixSingleQuoted(entry.value))"
        )
        return HStack(spacing: 10) {
            Text(renderedLine)
                .font(.caption.monospaced())
                .foregroundStyle(entry.enabled ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)

            Spacer(minLength: 8)

            Toggle(
                String(localized: "terminal.entry.enabled", defaultValue: "Enabled", table: "AuxViews"),
                isOn: Binding(
                    get: { entry.enabled },
                    set: { enabled in
                        Task { await store.setEntryEnabled(entry, enabled: enabled) }
                    }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled(store.isSavingShell)

            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(store.isSavingShell)
            .accessibilityLabel(String(localized: "terminal.entry.edit", defaultValue: "Edit Entry", table: "AuxViews"))

            Button(role: .destructive) {
                Task { await store.deleteEntry(entry) }
            } label: {
                Image(systemName: "trash")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(store.isSavingShell)
            .accessibilityLabel(
                String(localized: "terminal.entry.delete", defaultValue: "Delete Entry", table: "AuxViews")
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Section 4: Modern Terminal & CLI Presets (100% Delegated to BrewService)

    private var modernPresetsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(
                    String(
                        localized: "terminal.presets.title",
                        defaultValue: "Modern Terminal & CLI Presets",
                        table: "AuxViews"
                    ),
                    systemImage: "shippingbox.fill"
                )
                .font(.headline)

                Spacer()

                Text(
                    String(
                        localized: "terminal.presets.delegated_note",
                        defaultValue: "Installed via Homebrew (--dry-run preview + PTY)",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 270, maximum: 420), spacing: 12)
                ],
                spacing: 12
            ) {
                ForEach(store.presets) { preset in
                    presetCard(for: preset)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func presetCard(for preset: ShellToolPreset) -> some View {
        let installed = store.isPresetInstalled(preset)
        let initEnabled = store.isPresetShellInitEnabled(preset)
        let isPlanning = store.planningPresetID == preset.id

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(preset.displayName)
                            .font(.subheadline.weight(.semibold))
                        Text(preset.packageKind == .cask ? "Cask" : "Formula")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Text(preset.brewToken)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if installed {
                    Label(
                        String(localized: "terminal.presets.installed", defaultValue: "Installed", table: "AuxViews"),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                }
            }

            Text(localizedPresetSummary(for: preset))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if preset.id == "starship" {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "terminal.starship.prompt_style",
                            defaultValue: "Prompt Glyph Mode",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                    Picker(
                        String(
                            localized: "terminal.starship.prompt_style",
                            defaultValue: "Prompt Glyph Mode",
                            table: "AuxViews"
                        ),
                        selection: $store.starshipStyle
                    ) {
                        ForEach(StarshipPromptStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            Spacer(minLength: 2)

            HStack(spacing: 8) {
                Button {
                    Task { await store.preparePresetInstall(for: preset) }
                } label: {
                    HStack(spacing: 6) {
                        if isPlanning {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: installed ? "arrow.clockwise" : "arrow.down.circle")
                        }
                        Text(
                            installed
                                ? String(
                                    localized: "terminal.presets.reinstall",
                                    defaultValue: "Re-check / Install",
                                    table: "AuxViews"
                                )
                                : String(
                                    localized: "terminal.presets.install",
                                    defaultValue: "Install via Homebrew",
                                    table: "AuxViews"
                                )
                        )
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPlanning || store.isInstallingPreset || appState.hasActiveWriteTask)

                if preset.shellInitSnippet != nil {
                    Spacer()
                    Toggle(
                        String(localized: "terminal.presets.zsh_init", defaultValue: "Zsh Init", table: "AuxViews"),
                        isOn: Binding(
                            get: { initEnabled },
                            set: { enabled in
                                Task { await store.togglePresetInitEntry(for: preset, enabled: enabled) }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(store.isSavingShell)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 146, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func localizedPresetSummary(for preset: ShellToolPreset) -> String {
        switch preset.id {
        case "ghostty":
            String(
                localized: "terminal.preset.ghostty.summary",
                defaultValue: "Fast, native, GPU-accelerated terminal emulator.",
                table: "AuxViews"
            )
        case "iterm2":
            String(
                localized: "terminal.preset.iterm2.summary",
                defaultValue: "Feature-rich macOS terminal emulator.",
                table: "AuxViews"
            )
        case "starship":
            String(
                localized: "terminal.preset.starship.summary",
                defaultValue: "Cross-shell customizable prompt with Nerd Font or plain-text preset.",
                table: "AuxViews"
            )
        case "zoxide":
            String(
                localized: "terminal.preset.zoxide.summary",
                defaultValue: "Smarter cd command inspired by z and autojump.",
                table: "AuxViews"
            )
        case "fzf":
            String(
                localized: "terminal.preset.fzf.summary",
                defaultValue: "Command-line fuzzy finder with Zsh keybindings.",
                table: "AuxViews"
            )
        case "atuin":
            String(
                localized: "terminal.preset.atuin.summary",
                defaultValue: "Shell history search backed by local SQLite.",
                table: "AuxViews"
            )
        case "direnv":
            String(
                localized: "terminal.preset.direnv.summary",
                defaultValue: "Automatic per-directory environment loading.",
                table: "AuxViews"
            )
        case "eza":
            String(
                localized: "terminal.preset.eza.summary",
                defaultValue: "Modern replacement for ls with Git status support.",
                table: "AuxViews"
            )
        case "bat":
            String(
                localized: "terminal.preset.bat.summary",
                defaultValue: "Cat clone with syntax highlighting and Git integration.",
                table: "AuxViews"
            )
        case "ripgrep":
            String(
                localized: "terminal.preset.ripgrep.summary",
                defaultValue: "Ultra-fast recursive line-oriented search tool (rg).",
                table: "AuxViews"
            )
        case "fd":
            String(
                localized: "terminal.preset.fd.summary",
                defaultValue: "Simple, fast, and user-friendly alternative to find.",
                table: "AuxViews"
            )
        case "jq":
            String(
                localized: "terminal.preset.jq.summary",
                defaultValue: "Lightweight and flexible command-line JSON processor.",
                table: "AuxViews"
            )
        default:
            preset.summary
        }
    }
}

// MARK: - .zshrc Fenced-Block Diff & Symlink Confirmation Sheet

private struct ZshrcFenceDiffSheet: View {
    @Bindable var store: TerminalStore
    let pending: PendingFenceConfirmation

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(
                    systemName: pending.kind == .apply
                        ? "plus.rectangle.on.rectangle" : "minus.rectangle.portrait"
                )
                .font(.title2)
                .foregroundStyle(pending.kind == .apply ? Color.accentColor : Color.orange)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        pending.kind == .apply
                            ? String(
                                localized: "terminal.fence_sheet.apply_title",
                                defaultValue: "Apply CmdRack 4-Line Managed Fence",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "terminal.fence_sheet.remove_title",
                                defaultValue: "Remove CmdRack Managed Fence",
                                table: "AuxViews"
                            )
                    )
                    .font(.headline)

                    Text(pending.preview.targetPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if pending.isSymlinkTarget, let symlinkTarget = pending.symlinkTarget {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        String(
                            localized: "terminal.fence_sheet.symlink_title",
                            defaultValue: "Dotfiles Symlink Detected",
                            table: "AuxViews"
                        ),
                        systemImage: "link.badge.plus"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                    Text(
                        String(
                            localized: "terminal.fence_sheet.symlink_desc",
                            defaultValue:
                                "Target .zshrc is a symbolic link pointing to \(symlinkTarget). Confirm direct write to the resolved target (preserving the symlink), or copy the 4-line fenced block to paste manually.",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                    Toggle(
                        String(
                            localized: "terminal.fence_sheet.symlink_confirm",
                            defaultValue: "I confirm writing directly to symlink target (with automatic backup)",
                            table: "AuxViews"
                        ),
                        isOn: $store.allowSymlinkTargetWrite
                    )
                    .accessibilityIdentifier("cmdrack.terminal.confirmSymlink")

                    Button {
                        store.copyManagedFencedBlock()
                    } label: {
                        Label(
                            String(
                                localized: "terminal.fence_sheet.copy_fence",
                                defaultValue: "Copy 4-Line Fenced Block Instead",
                                table: "AuxViews"
                            ),
                            systemImage: "doc.on.doc"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(
                    String(
                        localized: "terminal.fence_sheet.diff_heading",
                        defaultValue:
                            "Unified Diff Preview (timestamped backup & /bin/zsh -n validation run before write)",
                        table: "AuxViews"
                    )
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                ScrollView([.vertical, .horizontal]) {
                    if pending.preview.hasChanges {
                        UnifiedDiffCodeView(diffText: CredentialRedactor.redact(pending.preview.unifiedDiff))
                    } else {
                        Text(
                            String(
                                localized: "terminal.fence_sheet.no_changes",
                                defaultValue: "No changes required — target .zshrc is already up to date.",
                                table: "AuxViews"
                            )
                        )
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(10)
                    }
                }
                .frame(height: 210)
                .background(
                    Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 0.75)
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    store.pendingFenceConfirmation = nil
                } label: {
                    Text(String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"))
                        .frame(minWidth: 78, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .disabled(store.isApplyingFence)

                Spacer()

                Button {
                    Task { await store.confirmPendingFenceMutation() }
                } label: {
                    Text(
                        pending.kind == .apply
                            ? String(
                                localized: "terminal.fence_sheet.confirm_apply",
                                defaultValue: "Backup & Apply Fence",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "terminal.fence_sheet.confirm_remove",
                                defaultValue: "Backup & Remove Fence",
                                table: "AuxViews"
                            )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canConfirmFenceMutation)
                .accessibilityIdentifier("cmdrack.terminal.confirmFenceWrite")
            }
        }
        .padding(20)
        .frame(width: 620)
    }
}

// MARK: - Preset Homebrew --dry-run Confirmation Sheet

private struct PresetInstallPlanSheet: View {
    @Bindable var store: TerminalStore
    let pending: PendingPresetInstallPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "terminal.preset_sheet.title",
                            defaultValue: "Confirm Homebrew Installation: \(pending.preset.displayName)",
                            table: "AuxViews"
                        )
                    )
                    .font(.headline)

                    let targets = pending.plans.map(\.target).joined(separator: ", ")
                    Text(
                        String(
                            localized: "terminal.preset_sheet.packages",
                            defaultValue: "Packages: \(targets)",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
            }

            if pending.requiresElevation {
                Label(
                    String(
                        localized: "terminal.preset_sheet.elevation_note",
                        defaultValue:
                            "Administrator authentication may be requested inside the terminal drawer during installation.",
                        table: "AuxViews"
                    ),
                    systemImage: "lock.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if pending.preset.id == "starship" && pending.starshipStyle == .plainText {
                Label(
                    String(
                        localized: "terminal.preset_sheet.starship_plaintext",
                        defaultValue:
                            "Plain Text preset selected: a backed-up ~/.config/starship.toml without Nerd Font icons will be created.",
                        table: "AuxViews"
                    ),
                    systemImage: "textformat"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            ScrollView([.vertical, .horizontal]) {
                Text(pending.combinedDryRunOutput)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 190)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.75)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    store.pendingPresetInstall = nil
                } label: {
                    Text(String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"))
                        .frame(minWidth: 78, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .disabled(store.isInstallingPreset)

                Spacer()

                Button {
                    store.confirmPendingPresetInstall()
                } label: {
                    Label(
                        String(
                            localized: "terminal.preset_sheet.confirm",
                            defaultValue: "Install in Terminal Drawer",
                            table: "AuxViews"
                        ),
                        systemImage: "play.fill"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isInstallingPreset)
            }
        }
        .padding(20)
        .frame(width: 600)
    }
}

// MARK: - Unified Diff Renderer & Chrome Pill

private struct UnifiedDiffCodeView: View {
    let diffText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(diffText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line)
                    .font(.caption.monospaced())
                    .foregroundStyle(color(for: line))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .background(background(for: line))
            }
        }
        .padding(.vertical, 6)
        .textSelection(.enabled)
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red
        }
        if line.hasPrefix("@@") {
            return .accentColor
        }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green.opacity(0.1)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red.opacity(0.1)
        }
        return .clear
    }
}

private struct TerminalChromePill: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        } else {
            content
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

#Preview {
    TerminalToolsView()
        .environment(AppState.preview())
        .frame(width: 980, height: 760)
}

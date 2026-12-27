import RackCore
import SwiftUI
import UniformTypeIdentifiers

/// Pure-Swift AST-sanitized Brewfile import sheet using non-blocking `.fileImporter`.
/// Owns a transient `@State private var sheetStore` so dismissal releases memory immediately.
struct BrewBundleSheet: View {
    @State private var sheetStore = BrewBundleSheetStore()
    @State private var isImporterPresented = false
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
            title: String(localized: "brewops.bundle.title", defaultValue: "Import Brewfile", table: "BrewOps"),
            subtitle: String(
                localized: "brewops.bundle.subtitle",
                defaultValue: "Pure-Swift AST parsing blocks dynamic Ruby code and diverts runtimes to vfox.",
                table: "BrewOps"
            ),
            systemImage: "doc.badge.gearshape",
            tone: .accent,
            scrollsBody: true,
            sizing: RackSheetSizing(minWidth: 640, idealWidth: 720, minHeight: 460, idealHeight: 540),
            cancel: RackSheetCancelAction(
                String(localized: "brewops.common.close", defaultValue: "Close", table: "BrewOps"),
                accessibilityID: "cmdrack.brew.bundleClose",
                action: onDismiss
            ),
            primary: RackSheetPrimaryAction(
                String(localized: "brewops.bundle.action.install", defaultValue: "Install Sanitized", table: "BrewOps"),
                accessibilityID: "cmdrack.brew.bundleInstall",
                isDisabled: !sheetStore.canExecute || isAppWriteTaskActive,
                isSubmitting: sheetStore.isExecuting,
                action: {
                    sheetStore.configureIfNeeded(appState: appState)
                    sheetStore.executeSanitizedBundle(onDismissBeforePTY: onDismiss)
                }
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if let errorMessage = sheetStore.errorMessage {
                    RackInlineBanner(severity: .error, style: .insetCard, message: errorMessage)
                } else if let statusMessage = sheetStore.statusMessage {
                    RackInlineBanner(severity: .success, style: .insetCard, message: statusMessage)
                }

                if !sheetStore.sanitizedBrewEnvWarnings.isEmpty {
                    RackInlineBanner(
                        severity: .warning,
                        style: .insetCard,
                        title: String(
                            localized: "brewops.bundle.env_warnings.title",
                            defaultValue: "brew.env Override Warnings",
                            table: "BrewOps"
                        ),
                        message: sheetStore.sanitizedBrewEnvWarnings.joined(separator: "\n")
                    )
                }

                pickerBar

                if let plan = sheetStore.bundlePlan {
                    planSections(plan)
                } else {
                    ContentUnavailableView(
                        String(
                            localized: "brewops.bundle.empty.title",
                            defaultValue: "Select a Brewfile",
                            table: "BrewOps"
                        ),
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(
                            String(
                                localized: "brewops.bundle.empty.body",
                                defaultValue:
                                    "CmdRack validates every line locally without running brew bundle list.",
                                table: "BrewOps"
                            )
                        )
                    )
                    .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
        }
        .secondaryFooter {
            if let plan = sheetStore.bundlePlan, plan.isSafe, !plan.sanitizedBrewfileText.isEmpty {
                Button {
                    sheetStore.copySanitizedBrewfile()
                } label: {
                    Label(
                        String(
                            localized: "brewops.bundle.action.copy", defaultValue: "Copy Brewfile", table: "BrewOps"),
                        systemImage: "doc.on.doc"
                    )
                }
                .buttonStyle(.bordered)
            }
        }
        .task {
            sheetStore.configureIfNeeded(appState: appState)
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first {
                    sheetStore.configureIfNeeded(appState: appState)
                    sheetStore.importBrewfile(from: url)
                }
            case let .failure(error):
                sheetStore.errorMessage = error.localizedDescription
            }
        }
    }

    private var pickerBar: some View {
        HStack(spacing: RackSpacing.xs) {
            Button {
                isImporterPresented = true
            } label: {
                Label(
                    String(
                        localized: "brewops.bundle.action.choose", defaultValue: "Choose Brewfile…", table: "BrewOps"),
                    systemImage: "folder"
                )
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("cmdrack.brew.bundleChoose")

            if let url = sheetStore.selectedFileURL {
                Text(url.lastPathComponent)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private func planSections(_ plan: BrewBundlePlan) -> some View {
        if !plan.rejections.isEmpty {
            RackSectionCard(
                title: String(
                    localized: "brewops.bundle.section.rejections",
                    defaultValue: "Security Rejections (Blocked)",
                    table: "BrewOps"
                ),
                systemImage: "xmark.shield.fill"
            ) {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    ForEach(Array(plan.rejections.enumerated()), id: \.offset) { _, rej in
                        HStack(alignment: .top, spacing: RackSpacing.xs) {
                            RackStatusBadge("L\(rej.lineNumber)", tone: .destructive, systemImage: "nosign")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rej.reason).font(.caption.weight(.medium))
                                Text(rej.snippet).font(RackTypography.code).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }

        if !sheetStore.dedupedVfoxRedirects.isEmpty {
            RackSectionCard(
                title: String(
                    localized: "brewops.bundle.section.vfox_redirects",
                    defaultValue: "Diverted to vfox",
                    table: "BrewOps"
                ),
                systemImage: "wrench.and.screwdriver"
            ) {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    ForEach(sheetStore.dedupedVfoxRedirects, id: \.formulaToken) { item in
                        HStack(spacing: RackSpacing.xs) {
                            Text(item.formulaToken).font(RackTypography.code)
                            Spacer()
                            RackStatusBadge(
                                item.vfoxPlugin ?? "vfox", tone: .warning, systemImage: "arrow.uturn.right"
                            )
                        }
                    }
                }
            }
        }

        if !plan.strippedExtensions.isEmpty {
            RackSectionCard(
                title: String(
                    localized: "brewops.bundle.section.stripped",
                    defaultValue: "Stripped Non-Homebrew Extensions",
                    table: "BrewOps"
                ),
                systemImage: "line.3.horizontal.decrease.circle"
            ) {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    ForEach(Array(plan.strippedExtensions.enumerated()), id: \.offset) { _, ext in
                        HStack(spacing: RackSpacing.xs) {
                            RackStatusBadge(ext.kind, tone: .neutral, systemImage: "minus.circle")
                            Text(ext.rawLine).font(RackTypography.code).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
        }

        if plan.isSafe && !plan.sanitizedBrewfileText.isEmpty {
            RackSectionCard(
                title: String(
                    localized: "brewops.bundle.section.sanitized",
                    defaultValue: "Sanitized Brewfile (Single-Quoted)",
                    table: "BrewOps"
                ),
                systemImage: "checkmark.shield.fill"
            ) {
                RackCodeContainer(text: plan.sanitizedBrewfileText, maxHeight: 180)
            }
        }
    }
}

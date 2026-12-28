import RackCore
import SwiftUI

/// Right-hand native `.inspector` content for `Apps · brew` (`min: 300, ideal: 350, max: 420`).
///
/// Hosts package header, single primary CTA, compact 4-tab segmented switcher (`Info` / `Deps` /
/// `Source` / `Health`), and lightweight tab subviews.
struct BrewPackageInspector: View {
    @Environment(\.openURL) private var openURL

    @Bindable var store: BrewStore
    let isAppWriteTaskActive: Bool

    @State private var didCopyCommand = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let result = store.selectedResult {
                ScrollView {
                    VStack(alignment: .leading, spacing: RackSpacing.md) {
                        headerSection(result: result, detail: store.selectedDetail)
                        actionBar(result: result)

                        Picker(selection: $store.selectedInspectorTab) {
                            ForEach(BrewInspectorTab.allCases) { tab in
                                Text(tab.title).tag(tab).accessibilityIdentifier(tab.accessibilityID)
                            }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("cmdrack.brew.inspector.tabs")

                        if let detailError = store.detailErrorMessage, store.selectedInspectorTab == .info {
                            RackInlineBanner(
                                severity: .warning,
                                style: .insetCard,
                                message: detailError
                            )
                        }

                        switch store.selectedInspectorTab {
                        case .info:
                            BrewInspectorInfoTab(store: store)
                        case .deps:
                            BrewInspectorDepsTab(store: store, result: result)
                        case .source:
                            BrewInspectorSourceTab(store: store)
                        case .health:
                            BrewInspectorHealthTab(store: store, result: result)
                        }
                    }
                    .padding(RackSpacing.md)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RackEmptyStateView(
                    title: String(
                        localized: "brew.inspector.empty.title",
                        defaultValue: "Select a Formula or Cask",
                        table: "CoreViews"
                    ),
                    systemImage: "shippingbox",
                    description: String(
                        localized: "brew.inspector.empty.body",
                        defaultValue:
                            "Inspect live brew info metadata, sanitized caveats, and --dry-run mutation plans.",
                        table: "CoreViews"
                    )
                )
            }
        }
        .onChange(of: store.selectedInspectorTab) { _, tab in
            if tab == .source {
                store.loadRubySourceIfNeeded(force: false)
            } else if tab == .health {
                store.loadMachOLinkageIfNeeded(force: false)
            }
        }
        .onChange(of: store.selectedResultID) { _, _ in
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopyCommand = false
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Header

    private func headerSection(result: BrewSearchResult, detail: BrewPackageDetail?) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(alignment: .center, spacing: RackSpacing.xs) {
                Text(detail?.displayName ?? result.record.displayName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                RackStatusBadge(result.record.kind == .cask ? "Cask" : "Formula", tone: .neutral)

                if store.isLoadingDetail {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: RackSpacing.xxs)
            }

            Text(verbatim: "\(result.record.fullName) · \(result.record.tap)")
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            let descriptionText = store.sanitizedSelectedDetailDescription ?? store.sanitizedDescription(for: result)
            if !descriptionText.isEmpty {
                Text(descriptionText)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            statusBadgesRow(result: result, detail: detail)
        }
    }

    @ViewBuilder
    private func statusBadgesRow(result: BrewSearchResult, detail: BrewPackageDetail?) -> some View {
        let needsElevation = detail?.requiresElevation == true || result.record.hasPkgArtifact
        let isDeprecated = result.record.deprecated || detail?.deprecated == true
        let isDisabled = result.record.disabled || detail?.disabled == true
        let isPinned = detail?.pinned ?? result.pinned
        let pinnedVersion = detail?.pinnedVersion ?? result.pinnedVersion

        if needsElevation || isDeprecated || isDisabled || isPinned {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                if needsElevation {
                    RackStatusBadge(
                        String(
                            localized: "brew.inspector.badge.elevation",
                            defaultValue: "Requires Admin Authentication (.pkg / sudo)",
                            table: "CoreViews"
                        ),
                        tone: .warning,
                        systemImage: "lock.fill"
                    )
                }
                HStack(spacing: RackSpacing.xs) {
                    if isPinned {
                        let pinLabel =
                            if let pinnedVersion, !pinnedVersion.isEmpty {
                                String(
                                    localized: "brew.inspector.badge.pinned_version",
                                    defaultValue: "Pinned (\(pinnedVersion))",
                                    table: "CoreViews"
                                )
                            } else {
                                String(
                                    localized: "brew.inspector.badge.pinned",
                                    defaultValue: "Pinned",
                                    table: "CoreViews"
                                )
                            }
                        RackStatusBadge(pinLabel, tone: .neutral, systemImage: "pin.fill")
                    }
                    if isDeprecated {
                        RackStatusBadge(
                            String(
                                localized: "brew.inspector.badge.deprecated", defaultValue: "Deprecated",
                                table: "CoreViews"
                            ),
                            tone: .warning, systemImage: "exclamationmark.triangle.fill"
                        )
                    }
                    if isDisabled {
                        RackStatusBadge(
                            String(
                                localized: "brew.inspector.badge.disabled", defaultValue: "Disabled", table: "CoreViews"
                            ),
                            tone: .destructive, systemImage: "nosign"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Action Bar

    private func actionBar(result: BrewSearchResult) -> some View {
        let isBusy = store.isPlanningMutation || store.isExecutingMutation || isAppWriteTaskActive
        let copyCommand = store.primaryCLICommand(for: result)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: RackSpacing.xs) {
                primaryAndLifecycleButtons(result: result, isBusy: isBusy)
                copyCLIButton(result: result, command: copyCommand)
                overflowMenu(result: result)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                HStack(spacing: RackSpacing.xs) {
                    primaryAndLifecycleButtons(result: result, isBusy: isBusy)
                    Spacer(minLength: 0)
                }
                HStack(spacing: RackSpacing.xs) {
                    copyCLIButton(result: result, command: copyCommand)
                    overflowMenu(result: result)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private func primaryAndLifecycleButtons(result: BrewSearchResult, isBusy: Bool) -> some View {
        if !result.isInstalled {
            Button {
                Task {
                    await store.preparePlan(
                        action: .install,
                        kind: result.record.kind,
                        target: result.record.token,
                        bypassRuntimeGuardrail: false
                    )
                }
            } label: {
                HStack(spacing: RackSpacing.xxs) {
                    if store.isPlanningMutation {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(String(localized: "brew.action.install", defaultValue: "Install…", table: "CoreViews"))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isBusy || result.record.disabled)
            .accessibilityIdentifier("cmdrack.brew.install")

            if result.record.kind == .cask {
                Button {
                    Task {
                        await store.preparePlan(
                            action: .install,
                            kind: .cask,
                            target: result.record.token,
                            bypassRuntimeGuardrail: false,
                            adoptExistingApp: true
                        )
                    }
                } label: {
                    Label(
                        String(
                            localized: "brew.action.adopt",
                            defaultValue: "Adopt…",
                            table: "BrewOps"
                        ),
                        systemImage: "square.and.arrow.down.on.square"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(isBusy || result.record.disabled)
                .accessibilityIdentifier("cmdrack.brew.adopt")
            }
        } else {
            if result.outdated {
                Button {
                    Task {
                        await store.preparePlan(
                            action: .upgrade, kind: result.record.kind, target: result.record.token
                        )
                    }
                } label: {
                    Label(
                        String(localized: "brew.action.upgrade", defaultValue: "Upgrade…", table: "CoreViews"),
                        systemImage: "arrow.up.circle.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isBusy)
                .accessibilityIdentifier("cmdrack.brew.upgrade")
            }
            Button(role: .destructive) {
                Task {
                    await store.preparePlan(
                        action: .uninstall, kind: result.record.kind, target: result.record.token
                    )
                }
            } label: {
                Label(
                    String(localized: "brew.action.uninstall", defaultValue: "Uninstall…", table: "CoreViews"),
                    systemImage: "trash"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isBusy)
            .accessibilityIdentifier("cmdrack.brew.uninstall")
        }
    }

    private func copyCLIButton(result: BrewSearchResult, command: String) -> some View {
        Button {
            store.copyPrimaryCLICommand(for: result)
            didCopyCommand = true
            copyResetTask?.cancel()
            copyResetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                didCopyCommand = false
            }
        } label: {
            Label(
                didCopyCommand
                    ? String(localized: "brew.action.copied", defaultValue: "Copied", table: "CoreViews")
                    : String(localized: "brew.action.copy_cli", defaultValue: "Copy CLI", table: "CoreViews"),
                systemImage: didCopyCommand ? "checkmark" : "doc.on.doc"
            )
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .help(command)
    }

    private func overflowMenu(result: BrewSearchResult) -> some View {
        let isBusy = store.isPlanningMutation || store.isExecutingMutation || isAppWriteTaskActive
        let isPinned = store.selectedDetail?.pinned ?? result.pinned

        return Menu {
            if result.isInstalled {
                Button {
                    Task {
                        await store.preparePlan(
                            action: .reinstall, kind: result.record.kind, target: result.record.token
                        )
                    }
                } label: {
                    Label(
                        String(localized: "brew.action.reinstall", defaultValue: "Reinstall…", table: "CoreViews"),
                        systemImage: "arrow.clockwise"
                    )
                }
                .disabled(isBusy)

                Button {
                    Task {
                        await store.togglePin(
                            kind: result.record.kind, target: result.record.token, currentlyPinned: isPinned
                        )
                    }
                } label: {
                    Label(
                        isPinned
                            ? String(localized: "brew.action.unpin", defaultValue: "Unpin", table: "CoreViews")
                            : String(localized: "brew.action.pin", defaultValue: "Pin", table: "CoreViews"),
                        systemImage: isPinned ? "pin.slash" : "pin"
                    )
                }
                .disabled(isBusy || store.isPinningPackage)

                Divider()
            }

            Button {
                store.copyPackageName(result)
            } label: {
                Label(
                    String(
                        localized: "brew.action.copy_package_name",
                        defaultValue: "Copy Package Name",
                        table: "CoreViews"
                    ),
                    systemImage: "textformat"
                )
            }

            if result.isInstalled {
                Button {
                    store.copyCLICommand(for: result, action: .uninstall)
                } label: {
                    Label(
                        String(
                            localized: "brew.action.copy_uninstall_cli",
                            defaultValue: "Copy Uninstall Command",
                            table: "CoreViews"
                        ),
                        systemImage: "terminal"
                    )
                }
            }

            if let homepageURL = RackURLValidator.validatedHTTPURL(from: store.selectedDetail?.homepage ?? "")
                ?? RackURLValidator.brewCatalogPageURL(for: result.record)
            {
                Divider()
                Button {
                    openURL(homepageURL)
                } label: {
                    Label(
                        String(
                            localized: "brew.action.open_homepage", defaultValue: "Open Homepage", table: "CoreViews"),
                        systemImage: "safari"
                    )
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .foregroundStyle(.secondary)
                .rackTouchHitTarget()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(String(localized: "brew.action.more", defaultValue: "More Actions", table: "CoreViews"))
    }
}

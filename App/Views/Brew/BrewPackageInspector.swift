import RackCore
import SwiftUI

/// Right-hand native `.inspector` content for `Apps · brew`.
///
/// Hosts package metadata, a single primary CTA (`Install…` or `Upgrade…`), non-destructive
/// `Copy CLI` with auto-resetting `Copied` feedback, overflow `…` menu (reserving Phase 6
/// `Reinstall…` / `Pin / Unpin` slots), and unified `RackSectionCard` / `RackCodeContainer` blocks.
struct BrewPackageInspector: View {
    @Environment(\.openURL) private var openURL

    let store: BrewStore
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

                        if let detailError = store.detailErrorMessage {
                            RackInlineBanner(
                                severity: .warning,
                                style: .insetCard,
                                message: detailError
                            )
                        }

                        if let detail = store.selectedDetail {
                            metadataCard(detail: detail)

                            if !detail.dependencies.isEmpty {
                                dependenciesCard(dependencies: detail.dependencies)
                            }

                            if result.record.kind == .formula && result.isInstalled
                                && (store.isLoadingRequiredBy || !store.selectedRequiredBy.isEmpty)
                            {
                                requiredByCard(
                                    dependents: store.selectedRequiredBy,
                                    isLoading: store.isLoadingRequiredBy
                                )
                            }

                            if !detail.appPaths.isEmpty {
                                appPathsCard(paths: detail.appPaths)
                            }

                            if let sanitizedCaveats = store.sanitizedSelectedDetailCaveats {
                                caveatsCard(sanitizedCaveats: sanitizedCaveats)
                            }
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

                RackStatusBadge(
                    result.record.kind == .cask ? "Cask" : "Formula",
                    tone: .neutral
                )

                if store.isLoadingDetail {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer(minLength: RackSpacing.xxs)
            }

            Text("\(result.record.fullName) · \(result.record.tap)")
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
        let isPinned = detail?.pinned == true || result.pinned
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
                        RackStatusBadge(
                            pinLabel,
                            tone: .neutral,
                            systemImage: "pin.fill"
                        )
                    }

                    if isDeprecated {
                        RackStatusBadge(
                            String(
                                localized: "brew.inspector.badge.deprecated",
                                defaultValue: "Deprecated",
                                table: "CoreViews"
                            ),
                            tone: .warning,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                    }

                    if isDisabled {
                        RackStatusBadge(
                            String(
                                localized: "brew.inspector.badge.disabled",
                                defaultValue: "Disabled",
                                table: "CoreViews"
                            ),
                            tone: .destructive,
                            systemImage: "nosign"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Action Bar (Single Primary CTA + Non-Destructive Copy CLI + Overflow Menu)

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
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(
                        String(
                            localized: "brew.action.install",
                            defaultValue: "Install…",
                            table: "CoreViews"
                        )
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isBusy || result.record.disabled)
            .accessibilityIdentifier("cmdrack.brew.install")
        } else {
            if result.outdated {
                Button {
                    Task {
                        await store.preparePlan(
                            action: .upgrade,
                            kind: result.record.kind,
                            target: result.record.token
                        )
                    }
                } label: {
                    Label(
                        String(
                            localized: "brew.action.upgrade",
                            defaultValue: "Upgrade…",
                            table: "CoreViews"
                        ),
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
                        action: .uninstall,
                        kind: result.record.kind,
                        target: result.record.token
                    )
                }
            } label: {
                Label(
                    String(
                        localized: "brew.action.uninstall",
                        defaultValue: "Uninstall…",
                        table: "CoreViews"
                    ),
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
        let isPinned = store.selectedDetail?.pinned == true || result.pinned

        return Menu {
            if result.isInstalled {
                Button {
                    Task {
                        await store.preparePlan(
                            action: .reinstall,
                            kind: result.record.kind,
                            target: result.record.token
                        )
                    }
                } label: {
                    Label(
                        String(
                            localized: "brew.action.reinstall",
                            defaultValue: "Reinstall…",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.clockwise"
                    )
                }
                .disabled(isBusy)

                Button {
                    Task {
                        await store.togglePin(
                            kind: result.record.kind,
                            target: result.record.token,
                            currentlyPinned: isPinned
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
                            localized: "brew.action.open_homepage",
                            defaultValue: "Open Homepage",
                            table: "CoreViews"
                        ),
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
        .accessibilityLabel(
            String(localized: "brew.action.more", defaultValue: "More Actions", table: "CoreViews")
        )
    }

    // MARK: - Detail Cards (L1 RackSectionCard + L2 RackCodeContainer)

    private func metadataCard(detail: BrewPackageDetail) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.metadata",
                defaultValue: "Package Metadata",
                table: "CoreViews"
            ),
            systemImage: "info.circle"
        ) {
            Grid(alignment: .leading, horizontalSpacing: RackSpacing.md, verticalSpacing: RackSpacing.xs) {
                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.version",
                            defaultValue: "Latest Version",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(detail.version.isEmpty ? "—" : detail.version)
                        .font(RackTypography.code)
                        .textSelection(.enabled)
                }

                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.installed",
                            defaultValue: "Installed",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(
                        detail.installedVersions.isEmpty
                            ? String(
                                localized: "brew.inspector.not_installed",
                                defaultValue: "Not installed",
                                table: "CoreViews"
                            )
                            : detail.installedVersions.joined(separator: ", ")
                    )
                    .font(RackTypography.code)
                    .textSelection(.enabled)
                }

                if !detail.homepage.isEmpty {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.homepage",
                                defaultValue: "Homepage",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if let homepageURL = RackURLValidator.validatedHTTPURL(from: detail.homepage) {
                            Link(detail.homepage, destination: homepageURL)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if let sanitizedHomepage = store.sanitizedSelectedDetailHomepage {
                            Text(sanitizedHomepage)
                                .font(RackTypography.code)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }

                if let installedOnRequest = detail.installedOnRequest {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.install_type",
                                defaultValue: "Install Type",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            installedOnRequest
                                ? String(
                                    localized: "brew.inspector.install_type.leaf",
                                    defaultValue: "Top-Level (Leaf)",
                                    table: "CoreViews"
                                )
                                : String(
                                    localized: "brew.inspector.install_type.dependency",
                                    defaultValue: "Installed as Dependency",
                                    table: "CoreViews"
                                )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.pinned {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.pinned",
                                defaultValue: "Upgrade Pin",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        let pinValue =
                            if let pinnedVersion = detail.pinnedVersion, !pinnedVersion.isEmpty {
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
                        Text(pinValue)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                }

                if detail.hasService {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.service",
                                defaultValue: "Background Service",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.service.available",
                                defaultValue: "Supported",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.kegOnly {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.keg_only",
                                defaultValue: "PATH Linking",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.keg_only.value",
                                defaultValue: "Keg-Only (not linked into PATH)",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }

                if detail.autoUpdates {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.auto_updates",
                                defaultValue: "Auto-Updates",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text(
                            String(
                                localized: "brew.inspector.auto_updates.value",
                                defaultValue: "Managed by App",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    private func requiredByCard(dependents: [String], isLoading: Bool) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.required_by",
                defaultValue: "Required By (\(dependents.count))",
                table: "CoreViews"
            ),
            systemImage: "arrow.triangle.pull"
        ) {
            if isLoading {
                HStack(spacing: RackSpacing.xs) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        String(
                            localized: "brew.inspector.required_by.loading",
                            defaultValue: "Checking installed reverse dependents…",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } else {
                Text(dependents.joined(separator: ", "))
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dependenciesCard(dependencies: [String]) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.dependencies",
                defaultValue: "Dependencies (\(dependencies.count))",
                table: "CoreViews"
            ),
            systemImage: "point.3.connected.trianglepath.dotted"
        ) {
            Text(dependencies.joined(separator: ", "))
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func appPathsCard(paths: [String]) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.app_paths",
                defaultValue: "Installed App Bundles",
                table: "CoreViews"
            ),
            systemImage: "app.badge.checkmark"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                ForEach(paths, id: \.self) { appPath in
                    Text(appPath)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func caveatsCard(sanitizedCaveats: String) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.section.caveats",
                defaultValue: "Caveats (Sanitized)",
                table: "CoreViews"
            ),
            systemImage: "text.alignleft"
        ) {
            // Horizontal-only scroll inside the Inspector's outer vertical ScrollView to avoid nested vertical scroll capture.
            RackCodeContainer(text: sanitizedCaveats, axes: .horizontal)
        }
    }
}

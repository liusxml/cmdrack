import RackCore
import SwiftUI

struct BrewCenterView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Bindable var store: BrewStore
    @State private var isGuardrailEscapeExpanded = false
    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchAndFilterChrome
            Divider()
            mainSplitWorkspace
        }
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .brew,
            onRefresh: { await store.refreshAll() },
            onSearchFocus: { isSearchFieldFocused = true },
            onForegroundRefresh: { await store.refreshAll() }
        )
        .onChange(of: store.activeGuardrailClassification) { _, _ in
            isGuardrailEscapeExpanded = false
        }
        .sheet(item: $store.presentedPlan) { presented in
            BrewMutationPreviewSheet(
                presentedPlan: presented,
                isExecuting: store.isExecutingMutation || appState.hasActiveWriteTask,
                onSwitchToVfox: { plugin in
                    store.presentedPlan = nil
                    jumpToVfox(plugin: plugin)
                },
                onBypassGuardrail: {
                    let plan = presented.plan
                    let presentationID = presented.id
                    Task {
                        await store.preparePlan(
                            action: plan.action,
                            kind: plan.kind,
                            target: plan.target,
                            bypassRuntimeGuardrail: true,
                            expectedPresentationID: presentationID
                        )
                    }
                },
                onConfirm: {
                    store.executePresentedPlan()
                },
                onCancel: {
                    store.presentedPlan = nil
                }
            )
        }
        .sheet(isPresented: $store.isEnvSettingsPresented) {
            BrewEnvSettingsSheet(
                store: store,
                viewMode: appState.viewMode,
                onOpenAppSettings: {
                    store.isEnvSettingsPresented = false
                    openSettings()
                }
            )
        }
    }

    // MARK: - Top Control Chrome (Liquid Glass on Control Layer Only)

    private var searchAndFilterChrome: some View {
        VStack(alignment: .leading, spacing: 10) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        TextField(
                            String(
                                localized: "brew.search.placeholder",
                                defaultValue: "Search Homebrew Formulae & Casks (⌘F)…",
                                table: "CoreViews"
                            ),
                            text: $store.searchQuery
                        )
                        .textFieldStyle(.plain)
                        .focused($isSearchFieldFocused)
                        .accessibilityIdentifier("cmdrack.brew.search")

                        if !store.searchQuery.isEmpty {
                            Button {
                                store.applyQuickSearch("")
                                isSearchFieldFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                String(
                                    localized: "brew.search.clear",
                                    defaultValue: "Clear search",
                                    table: "CoreViews"
                                )
                            )
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .frame(minHeight: 36)
                    .modifier(BrewChromeSurfaceStyle(reduceTransparency: reduceTransparency))

                    Button {
                        Task { await store.syncCatalog(force: true) }
                    } label: {
                        HStack(spacing: 6) {
                            if store.isSyncingCatalog {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(
                                String(
                                    localized: "brew.action.sync_catalog",
                                    defaultValue: "Sync Catalog",
                                    table: "CoreViews"
                                )
                            )
                        }
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 36, minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSyncingCatalog)
                    .modifier(BrewChromeSurfaceStyle(reduceTransparency: reduceTransparency))
                    .accessibilityIdentifier("cmdrack.brew.syncCatalog")

                    Button {
                        store.loadBrewEnvSettings()
                        store.isEnvSettingsPresented = true
                    } label: {
                        Label(
                            String(
                                localized: "brew.action.env_settings",
                                defaultValue: "brew.env",
                                table: "CoreViews"
                            ),
                            systemImage: "slider.horizontal.3"
                        )
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 36, minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(BrewChromeSurfaceStyle(reduceTransparency: reduceTransparency))
                    .accessibilityIdentifier("cmdrack.brew.envSettings")
                }
            }

            HStack(spacing: 8) {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(BrewFilterCategory.allCases) { category in
                            filterChipButton(for: category)
                        }
                    }
                }

                Spacer(minLength: 8)

                catalogMetadataSummary
            }

            if let syncMessage = store.syncStatusMessage {
                Text(syncMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func filterChipButton(for category: BrewFilterCategory) -> some View {
        let isSelected = store.selectedFilter == category
        return Button {
            store.selectedFilter = category
        } label: {
            HStack(spacing: 4) {
                Text(category.title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                if category == .outdated && store.outdatedCount > 0 {
                    Text("\(store.outdatedCount)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.orange.opacity(0.2), in: Capsule())
                }
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .frame(minWidth: 36, minHeight: 36)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(BrewFilterChipStyle(isSelected: isSelected, reduceTransparency: reduceTransparency))
        .accessibilityIdentifier(category.accessibilityID)
    }

    private var catalogMetadataSummary: some View {
        HStack(spacing: 10) {
            if let duration = store.lastSearchDurationMS, !store.searchQuery.isEmpty {
                Text(
                    String(
                        localized: "brew.meta.search_latency",
                        defaultValue: "\(store.results.count) results · \(duration) ms",
                        table: "CoreViews"
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            } else {
                Text(
                    String(
                        localized: "brew.meta.counts",
                        defaultValue: "\(store.installedCount) installed · \(store.totalCatalogCount) indexed",
                        table: "CoreViews"
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Split Workspace (Dense List + Inspector — Zero Liquid Glass on Content)

    @ViewBuilder
    private var mainSplitWorkspace: some View {
        if store.isInspectorPresented {
            HSplitView {
                resultsPane
                    .frame(minWidth: 320, idealWidth: 400, maxWidth: 520, maxHeight: .infinity)

                inspectorPane
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            resultsPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var resultsPane: some View {
        VStack(spacing: 0) {
            if let errorMessage = store.recoverableErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        store.executeSearchImmediately()
                    } label: {
                        Text(String(localized: "brew.action.retry", defaultValue: "Retry", table: "CoreViews"))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(.orange.opacity(0.12))
                Divider()
            }

            if let guardrail = store.activeGuardrailClassification, guardrail.shouldRedirectToVfox {
                runtimeGuardrailBanner(classification: guardrail)
                    .padding(12)
                Divider()
            }

            if store.isSearching && store.results.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(
                        String(
                            localized: "brew.search.loading",
                            defaultValue: "Searching local Homebrew FTS5 index…",
                            table: "CoreViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.results.isEmpty {
                emptyResultsState
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.results) { item in
                            packageRowButton(for: item)
                        }
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Divider()
                quickSuggestionsFooter
            }
        }
    }

    private func packageRowButton(for item: BrewSearchResult) -> some View {
        let isSelected = store.selectedResultID == item.id
        return Button {
            store.selectedResultID = item.id
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.record.kind == .cask ? "macwindow" : "terminal")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 22, height: 22)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.record.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(item.record.kind == .cask ? "Cask" : "Formula")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())

                        if item.record.runtimeOwner == "vfox" {
                            Text("vfox")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.orange.opacity(0.14), in: Capsule())
                        }

                        if item.record.hasPkgArtifact {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .help(
                                    String(
                                        localized: "brew.badge.pkg_elevation_help",
                                        defaultValue: "Contains .pkg installer (administrator authentication required)",
                                        table: "CoreViews"
                                    )
                                )
                        }
                    }

                    if !item.record.desc.isEmpty {
                        Text(store.sanitizedDescription(for: item))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    if let installedVersion = item.installedVersion {
                        Text(installedVersion)
                            .font(.caption.monospaced())
                            .foregroundStyle(item.outdated ? .orange : .green)
                            .lineLimit(1)
                    } else if !item.record.version.isEmpty {
                        Text(item.record.version)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if item.outdated {
                        Text(
                            String(
                                localized: "brew.badge.outdated",
                                defaultValue: "Outdated",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                    } else if item.isInstalled {
                        Text(
                            String(
                                localized: "brew.badge.installed",
                                defaultValue: "Installed",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cmdrack.brew.row.\(item.record.token)")
    }

    private var emptyResultsState: some View {
        VStack(spacing: 12) {
            Image(systemName: store.totalCatalogCount == 0 ? "arrow.down.circle" : "magnifyingglass")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(
                store.totalCatalogCount == 0
                    ? String(
                        localized: "brew.empty.catalog_not_synced.title",
                        defaultValue: "Local Homebrew Catalog Empty",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.empty.no_matches.title",
                        defaultValue: "No Matching Packages",
                        table: "CoreViews"
                    )
            )
            .font(.headline)

            Text(
                store.totalCatalogCount == 0
                    ? String(
                        localized: "brew.empty.catalog_not_synced.body",
                        defaultValue:
                            "Sync the official Homebrew Formula and Cask JSON catalog for instant local FTS5 search.",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.empty.no_matches.body",
                        defaultValue: "Try another Formula or Cask name, clear your filter, or sync the local catalog.",
                        table: "CoreViews"
                    )
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)

            HStack(spacing: 10) {
                if store.selectedFilter != .all || !store.searchQuery.isEmpty {
                    Button {
                        store.selectedFilter = .all
                        store.applyQuickSearch("")
                    } label: {
                        Text(
                            String(
                                localized: "brew.empty.reset_filters",
                                defaultValue: "Reset Search & Filters",
                                table: "CoreViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    Task { await store.syncCatalog(force: true) }
                } label: {
                    Text(
                        String(
                            localized: "brew.action.sync_catalog",
                            defaultValue: "Sync Catalog",
                            table: "CoreViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var quickSuggestionsFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    localized: "brew.suggestions.title",
                    defaultValue: "Quick Search Local Catalog",
                    table: "CoreViews"
                )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(BrewStore.quickSearchSuggestions, id: \.self) { term in
                        Button {
                            store.applyQuickSearch(term)
                        } label: {
                            Text(term)
                                .font(.caption.monospaced())
                                .frame(minHeight: 36)
                                .padding(.horizontal, 10)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Runtime Guardrail Redirect Card (Locked Accessibility IDs)

    private func runtimeGuardrailBanner(classification: OwnershipClassification) -> some View {
        let plugin = classification.vfoxPlugin ?? "vfox"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "brew.guardrail.title",
                            defaultValue: "Recommended: Manage '\(classification.formulaToken)' with vfox",
                            table: "CoreViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Text(
                        String(
                            localized: "brew.guardrail.body",
                            defaultValue:
                                "Language runtimes installed via Homebrew can shadow vfox shims in PATH. Use vfox plugin '\(plugin)' for clean multi-version switching.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button {
                    jumpToVfox(plugin: plugin)
                } label: {
                    Label(
                        String(
                            localized: "brew.guardrail.jump_vfox",
                            defaultValue: "Open '\(plugin)' in SDKs · vfox",
                            table: "CoreViews"
                        ),
                        systemImage: "wrench.and.screwdriver"
                    )
                    .font(.callout.weight(.semibold))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("cmdrack.brew.guardrailJumpVfox")
            }

            DisclosureGroup(
                isExpanded: $isGuardrailEscapeExpanded,
                content: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(
                            String(
                                localized: "brew.guardrail.escape_warning",
                                defaultValue:
                                    "Bypassing this guardrail installs a Homebrew Formula directly and may conflict with vfox PATH ordering.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        Button {
                            Task {
                                await store.preparePlan(
                                    action: .install,
                                    kind: .formula,
                                    target: classification.formulaToken,
                                    bypassRuntimeGuardrail: true
                                )
                            }
                        } label: {
                            Text(
                                String(
                                    localized: "brew.guardrail.bypass_install",
                                    defaultValue: "Still Install '\(classification.formulaToken)' via Homebrew…",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isPlanningMutation || store.isExecutingMutation)
                        .accessibilityIdentifier("cmdrack.brew.guardrailBypassInstall")
                    }
                    .padding(.top, 6)
                },
                label: {
                    Text(
                        String(
                            localized: "brew.guardrail.escape_toggle",
                            defaultValue: "Advanced Override: Install via Homebrew Instead",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
            )
            .accessibilityIdentifier("cmdrack.brew.escapeToggle")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.orange.opacity(0.35), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cmdrack.brew.guardrailCard")
    }

    // MARK: - Right-Hand Package Detail Inspector

    @ViewBuilder
    private var inspectorPane: some View {
        if let result = store.selectedResult {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    inspectorHeader(result: result, detail: store.selectedDetail)
                    inspectorActionBar(result: result)

                    if let detailError = store.detailErrorMessage {
                        Label(detailError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if let detail = store.selectedDetail {
                        inspectorMetadataCard(detail: detail)

                        if !detail.dependencies.isEmpty {
                            inspectorDependenciesCard(dependencies: detail.dependencies)
                        }

                        if !detail.appPaths.isEmpty {
                            inspectorAppPathsCard(paths: detail.appPaths)
                        }

                        if let rawCaveats = detail.caveats,
                            !rawCaveats.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        {
                            inspectorCaveatsCard(rawCaveats: rawCaveats)
                        }
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(
                    String(
                        localized: "brew.inspector.empty.title",
                        defaultValue: "Select a Formula or Cask",
                        table: "CoreViews"
                    )
                )
                .font(.headline)
                Text(
                    String(
                        localized: "brew.inspector.empty.body",
                        defaultValue:
                            "Inspect live brew info metadata, sanitized caveats, and --dry-run mutation plans.",
                        table: "CoreViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func inspectorHeader(result: BrewSearchResult, detail: BrewPackageDetail?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(detail?.displayName ?? result.record.displayName)
                            .font(.title2.weight(.semibold))
                            .textSelection(.enabled)

                        Text(result.record.kind == .cask ? "Cask" : "Formula")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())

                        if store.isLoadingDetail {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    Text("\(result.record.fullName) · \(result.record.tap)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Spacer()
            }

            let rawDesc = detail?.desc.isEmpty == false ? (detail?.desc ?? "") : result.record.desc
            if !rawDesc.isEmpty {
                Text(CredentialRedactor.sanitizeUntrustedText(rawDesc, maxLength: 320))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if detail?.requiresElevation == true || result.record.hasPkgArtifact {
                    Label(
                        String(
                            localized: "brew.inspector.badge.elevation",
                            defaultValue: "Requires Admin Authentication (.pkg / sudo)",
                            table: "CoreViews"
                        ),
                        systemImage: "lock.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.14), in: Capsule())
                }

                if result.record.deprecated || detail?.deprecated == true {
                    Text(
                        String(
                            localized: "brew.inspector.badge.deprecated", defaultValue: "Deprecated", table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.14), in: Capsule())
                }

                if result.record.disabled || detail?.disabled == true {
                    Text(
                        String(localized: "brew.inspector.badge.disabled", defaultValue: "Disabled", table: "CoreViews")
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.red.opacity(0.14), in: Capsule())
                }
            }
        }
    }

    private func inspectorActionBar(result: BrewSearchResult) -> some View {
        let isBusy = store.isPlanningMutation || store.isExecutingMutation || appState.hasActiveWriteTask
        return HStack(spacing: 10) {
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
                    HStack(spacing: 6) {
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
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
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
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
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
                    .frame(minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)
                .accessibilityIdentifier("cmdrack.brew.uninstall")
            }

            Button {
                store.copyCLICommand(
                    for: result,
                    action: result.isInstalled ? (result.outdated ? .upgrade : .uninstall) : .install
                )
            } label: {
                Label(
                    String(
                        localized: "brew.action.copy_cli",
                        defaultValue: "Copy CLI",
                        table: "CoreViews"
                    ),
                    systemImage: "doc.on.doc"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)

            Spacer()
        }
    }

    private func inspectorMetadataCard(detail: BrewPackageDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(
                String(
                    localized: "brew.inspector.section.metadata",
                    defaultValue: "Package Metadata",
                    table: "CoreViews"
                )
            )
            .font(.subheadline.weight(.semibold))

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.version", defaultValue: "Latest Version",
                            table: "CoreViews")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(detail.version.isEmpty ? "—" : detail.version)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }

                GridRow {
                    Text(
                        String(
                            localized: "brew.inspector.field.installed", defaultValue: "Installed", table: "CoreViews")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(
                        detail.installedVersions.isEmpty
                            ? String(
                                localized: "brew.inspector.not_installed", defaultValue: "Not installed",
                                table: "CoreViews")
                            : detail.installedVersions.joined(separator: ", ")
                    )
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                }

                if !detail.homepage.isEmpty {
                    GridRow {
                        Text(
                            String(
                                localized: "brew.inspector.field.homepage", defaultValue: "Homepage", table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if let homepageURL = Self.validatedHTTPURL(from: detail.homepage) {
                            Link(detail.homepage, destination: homepageURL)
                                .font(.caption)
                                .lineLimit(1)
                        } else {
                            Text(CredentialRedactor.sanitizeUntrustedText(detail.homepage, maxLength: 200))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func inspectorDependenciesCard(dependencies: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(
                String(
                    localized: "brew.inspector.section.dependencies",
                    defaultValue: "Dependencies (\(dependencies.count))",
                    table: "CoreViews"
                )
            )
            .font(.subheadline.weight(.semibold))

            Text(dependencies.joined(separator: ", "))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func inspectorAppPathsCard(paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    localized: "brew.inspector.section.app_paths",
                    defaultValue: "Installed App Bundles",
                    table: "CoreViews"
                )
            )
            .font(.subheadline.weight(.semibold))

            ForEach(paths, id: \.self) { appPath in
                Text(appPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func inspectorCaveatsCard(rawCaveats: String) -> some View {
        let sanitized = BrewStore.sanitizeMultilineUntrustedText(rawCaveats, maxLength: 2_000)
        return VStack(alignment: .leading, spacing: 8) {
            Label(
                String(
                    localized: "brew.inspector.section.caveats",
                    defaultValue: "Caveats (Sanitized)",
                    table: "CoreViews"
                ),
                systemImage: "info.circle"
            )
            .font(.subheadline.weight(.semibold))

            Text(sanitized)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    // MARK: - Navigation Helper

    private func jumpToVfox(plugin: String) {
        appState.navigate(to: .vfox(selectPlugin: plugin))
    }

    private static func validatedHTTPURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host,
            !host.isEmpty
        else {
            return nil
        }
        return url
    }
}

// MARK: - Two-Stage --dry-run Mutation Preview Confirmation Sheet

private struct BrewMutationPreviewSheet: View {
    let presentedPlan: PresentedBrewMutationPlan
    let isExecuting: Bool
    let onSwitchToVfox: (String) -> Void
    let onBypassGuardrail: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var isBypassExpanded = false

    private var plan: BrewMutationPlan { presentedPlan.plan }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    commandSummaryCard

                    if plan.shouldRedirectToVfox, let guardrail = plan.guardrailClassification {
                        guardrailRedirectBlock(guardrail: guardrail)
                    } else {
                        if plan.requiresElevation {
                            elevationNoticeBanner
                        }

                        if !plan.affectedPackages.isEmpty {
                            affectedPackagesCard
                        }

                        dryRunOutputCard
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer
        }
        .frame(width: 600, height: 480)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    String(
                        localized: "brew.plan.sheet.title",
                        defaultValue: "Review Homebrew --dry-run Plan",
                        table: "CoreViews"
                    )
                )
                .font(.headline)

                Text(
                    "\(plan.action.rawValue.capitalized) · \(plan.kind == .cask ? "Cask" : "Formula") · \(plan.target)"
                )
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var commandSummaryCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(
                String(
                    localized: "brew.plan.sheet.command",
                    defaultValue: "Command",
                    table: "CoreViews"
                )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            Text("brew \(plan.arguments.joined(separator: " "))")
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func guardrailRedirectBlock(guardrail: OwnershipClassification) -> some View {
        let plugin = guardrail.vfoxPlugin ?? "vfox"
        return VStack(alignment: .leading, spacing: 10) {
            Label(
                String(
                    localized: "brew.plan.sheet.guardrail_blocked",
                    defaultValue:
                        "Blocked by runtime guardrail: '\(plan.target)' is a language runtime recommended for vfox plugin '\(plugin)'.",
                    table: "CoreViews"
                ),
                systemImage: "arrow.triangle.branch"
            )
            .font(.callout.weight(.semibold))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                onSwitchToVfox(plugin)
            } label: {
                Label(
                    String(
                        localized: "brew.guardrail.jump_vfox",
                        defaultValue: "Open '\(plugin)' in SDKs · vfox",
                        table: "CoreViews"
                    ),
                    systemImage: "wrench.and.screwdriver"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)

            DisclosureGroup(
                isExpanded: $isBypassExpanded,
                content: {
                    Button {
                        onBypassGuardrail()
                    } label: {
                        Text(
                            String(
                                localized: "brew.plan.sheet.bypass_replan",
                                defaultValue: "Override Guardrail & Preview Homebrew --dry-run",
                                table: "CoreViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
                },
                label: {
                    Text(
                        String(
                            localized: "brew.guardrail.escape_toggle",
                            defaultValue: "Advanced Override: Install via Homebrew Instead",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var elevationNoticeBanner: some View {
        let reasonsText = plan.elevationReasons.joined(separator: ", ")
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    String(
                        localized: "brew.plan.sheet.elevation_title",
                        defaultValue: "Administrator Authentication Required",
                        table: "CoreViews"
                    )
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)

                Text(
                    String(
                        localized: "brew.plan.sheet.elevation_body",
                        defaultValue:
                            "Reasons: \(reasonsText). The interactive terminal drawer will open and focus automatically for password or Touch ID.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var affectedPackagesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    localized: "brew.plan.sheet.affected",
                    defaultValue: "Affected Packages (\(plan.affectedPackages.count))",
                    table: "CoreViews"
                )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            Text(plan.affectedPackages.joined(separator: ", "))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var dryRunOutputCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    localized: "brew.plan.sheet.dry_run_output",
                    defaultValue: "Live --dry-run Output",
                    table: "CoreViews"
                )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            ScrollView {
                Text(
                    plan.dryRunOutput.isEmpty
                        ? String(
                            localized: "brew.plan.sheet.dry_run_empty",
                            defaultValue: "No additional dry-run output reported.",
                            table: "CoreViews"
                        )
                        : BrewStore.sanitizeMultilineUntrustedText(plan.dryRunOutput, maxLength: 4_000)
                )
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(minHeight: 120, maxHeight: 180)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Text(String(localized: "brew.plan.sheet.cancel", defaultValue: "Cancel", table: "CoreViews"))
                    .frame(minWidth: 80, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isExecuting)
            .accessibilityIdentifier("cmdrack.brew.planCancel")

            Spacer()

            Button(action: onConfirm) {
                HStack(spacing: 6) {
                    if isExecuting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "play.fill")
                    }
                    Text(
                        String(
                            localized: "brew.plan.sheet.confirm",
                            defaultValue: "Confirm & Execute",
                            table: "CoreViews"
                        )
                    )
                }
                .frame(minHeight: 36)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .disabled(isExecuting || plan.shouldRedirectToVfox)
            .accessibilityIdentifier("cmdrack.brew.planConfirm")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

// MARK: - Non-Proxy brew.env Settings Sheet (Gated by UIViewMode)

private struct BrewEnvSettingsSheet: View {
    @Bindable var store: BrewStore
    let viewMode: UIViewMode
    let onOpenAppSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "brew.env.title",
                            defaultValue: "Homebrew Non-Proxy Settings (brew.env)",
                            table: "CoreViews"
                        )
                    )
                    .font(.headline)

                    Text(
                        String(
                            localized: "brew.env.subtitle",
                            defaultValue:
                                "In-place incremental edits with pre-write backup. Proxy settings remain managed exclusively in Settings.",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Form {
                Section(
                    String(
                        localized: "brew.env.section.recommended",
                        defaultValue: "Recommended Optimizations",
                        table: "CoreViews"
                    )
                ) {
                    Toggle(
                        String(
                            localized: "brew.env.no_env_hints",
                            defaultValue: "Hide repetitive environment hints (HOMEBREW_NO_ENV_HINTS=1)",
                            table: "CoreViews"
                        ),
                        isOn: $store.envSettings.noEnvHints
                    )

                    TextField(
                        String(
                            localized: "brew.env.cleanup_days",
                            defaultValue: "Cleanup max age in days (HOMEBREW_CLEANUP_MAX_AGE_DAYS)",
                            table: "CoreViews"
                        ),
                        text: $store.cleanupDaysText
                    )

                    TextField(
                        String(
                            localized: "brew.env.auto_update_secs",
                            defaultValue: "Auto-update interval in seconds (HOMEBREW_AUTO_UPDATE_SECS)",
                            table: "CoreViews"
                        ),
                        text: $store.autoUpdateSecsText
                    )

                    Button {
                        store.applyRecommendedBrewEnvDefaults()
                    } label: {
                        Text(
                            String(
                                localized: "brew.env.apply_recommended",
                                defaultValue: "Fill Recommended Defaults (14 days / 86400 s)",
                                table: "CoreViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }

                if viewMode == .advanced {
                    Section(
                        String(
                            localized: "brew.env.section.advanced",
                            defaultValue: "Advanced Overrides (Use with Caution)",
                            table: "CoreViews"
                        )
                    ) {
                        Toggle(
                            String(
                                localized: "brew.env.no_ask",
                                defaultValue: "Skip interactive confirmation prompts (HOMEBREW_NO_ASK=1)",
                                table: "CoreViews"
                            ),
                            isOn: $store.envSettings.noAsk
                        )

                        Toggle(
                            String(
                                localized: "brew.env.no_auto_update",
                                defaultValue: "Disable automatic Homebrew updates (HOMEBREW_NO_AUTO_UPDATE=1)",
                                table: "CoreViews"
                            ),
                            isOn: $store.envSettings.noAutoUpdate
                        )

                        TextField(
                            String(
                                localized: "brew.env.download_concurrency",
                                defaultValue: "Download concurrency (HOMEBREW_DOWNLOAD_CONCURRENCY)",
                                table: "CoreViews"
                            ),
                            text: $store.downloadConcurrencyText
                        )

                        TextField(
                            String(
                                localized: "brew.env.api_domain",
                                defaultValue: "Custom API domain (HOMEBREW_API_DOMAIN)",
                                table: "CoreViews"
                            ),
                            text: $store.apiDomainText
                        )
                    }
                } else {
                    Section {
                        HStack {
                            Text(
                                String(
                                    localized: "brew.env.advanced_hidden",
                                    defaultValue:
                                        "Switch to Advanced mode in Settings to reveal high-impact brew.env overrides.",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer()
                            Button(action: onOpenAppSettings) {
                                Text(
                                    String(
                                        localized: "brew.env.open_settings",
                                        defaultValue: "Open Settings",
                                        table: "CoreViews"
                                    )
                                )
                                .frame(minHeight: 36)
                                .padding(.horizontal, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if let validationError = store.envSettingsValidationError {
                    Section {
                        Label(validationError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if let status = store.envSettingsStatusMessage {
                    Section {
                        Label(status, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button {
                    dismiss()
                } label: {
                    Text(String(localized: "brew.env.close", defaultValue: "Close", table: "CoreViews"))
                        .frame(minWidth: 72, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    store.saveBrewEnvSettings()
                } label: {
                    Text(String(localized: "brew.env.save", defaultValue: "Save to brew.env", table: "CoreViews"))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isSavingEnvSettings)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 500)
    }
}

// MARK: - Control Chrome Modifiers

private struct BrewChromeSurfaceStyle: ViewModifier {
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

private struct BrewFilterChipStyle: ViewModifier {
    let isSelected: Bool
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    isSelected ? Color.accentColor.opacity(0.18) : Color(nsColor: .controlBackgroundColor),
                    in: Capsule()
                )
        } else {
            content
                .glassEffect(
                    isSelected ? .regular.tint(.accentColor.opacity(0.25)).interactive() : .regular.interactive(),
                    in: Capsule()
                )
        }
    }
}

#Preview {
    let previewState = AppState.preview()
    BrewCenterView(store: previewState.workspaceStores.brew)
        .environment(previewState)
        .frame(width: 960, height: 700)
}

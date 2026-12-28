import RackCore
import SwiftUI

/// Section 5: Redacted `mcp.jsonl` audit log viewer.
///
/// Uses `ViewThatFits` for dual tool/status filters (zero clipping on `920 pt` windows), stable
/// composite `MCPAuditLogRowItem.id` (zero `id: \.offset`), and full `.contextMenu` row actions.
struct MCPAuditLogCard: View {
    @Bindable var store: AIMCPStore
    @State private var isCompactToolbar = false
    @State private var isCompactFilters = false

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "mcp.audit.title",
                defaultValue: "Sanitized MCP Audit Log (mcp.jsonl)",
                table: "AuxViews"
            ),
            systemImage: "list.bullet.rectangle",
            subtitle: store.mcpLogFilePath
        ) {
            if isCompactToolbar {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    filterControls
                    utilityButtons
                }
            } else {
                HStack(spacing: RackSpacing.sm) {
                    filterControls
                    Spacer(minLength: RackSpacing.xs)
                    utilityButtons
                }
            }

            if let auditError = store.auditLogErrorMessage {
                RackInlineBanner(
                    severity: .error,
                    style: .insetCard,
                    message: auditError,
                    actionTitle: String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"),
                    onAction: { store.refreshAuditLogOnly() }
                )
            }

            if store.filteredAuditLogItems.isEmpty {
                RackEmptyStateView(
                    title: String(
                        localized: "mcp.audit.empty.title",
                        defaultValue: "No MCP Tool Calls Recorded",
                        table: "AuxViews"
                    ),
                    systemImage: "doc.text.magnifyingglass",
                    description: String(
                        localized: "mcp.audit.empty.desc",
                        defaultValue:
                            "Redacted tool invocations appended by cmdrack mcp-server will appear here with correlation IDs and latency.",
                        table: "AuxViews"
                    )
                )
                .frame(minHeight: 140)
            } else {
                LazyVStack(spacing: RackSpacing.xs) {
                    ForEach(store.filteredAuditLogItems) { item in
                        MCPAuditLogRow(
                            item: item,
                            onCopyEntry: { store.copyAuditLogEntry(item) },
                            onCopyCorrelationID: {
                                store.copyText(
                                    item.entry.correlationID.uuidString.lowercased(),
                                    confirmationMessage: String(
                                        localized: "mcp.status.cid_copied",
                                        defaultValue: "Copied correlation ID to the clipboard.",
                                        table: "AuxViews"
                                    )
                                )
                            },
                            onFilterByTool: {
                                store.auditToolFilter = item.entry.tool
                            },
                            onRevealLogFile: {
                                store.revealMCPLogInFinder()
                            }
                        )
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            let compactBar = width < 760
            if isCompactToolbar != compactBar {
                isCompactToolbar = compactBar
            }
            let compactFilter = width < 480
            if isCompactFilters != compactFilter {
                isCompactFilters = compactFilter
            }
        }
    }

    @ViewBuilder
    private var filterControls: some View {
        if isCompactFilters {
            HStack(spacing: RackSpacing.xs) {
                toolPicker
                statusMenuPicker
            }
        } else {
            HStack(spacing: RackSpacing.xs) {
                toolPicker
                statusSegmentedPicker
            }
        }
    }

    private var toolPicker: some View {
        Picker(
            String(localized: "mcp.audit.tool_filter", defaultValue: "Tool", table: "AuxViews"),
            selection: $store.auditToolFilter
        ) {
            Text(String(localized: "mcp.audit.filter.all_tools", defaultValue: "All Tools", table: "AuxViews"))
                .tag("all")
            ForEach(store.mcpToolDocs) { tool in
                Text(tool.name).tag(tool.name)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var statusSegmentedPicker: some View {
        Picker(
            String(localized: "mcp.audit.status_filter", defaultValue: "Status", table: "AuxViews"),
            selection: $store.auditStatusFilter
        ) {
            ForEach(MCPAuditStatusFilter.allCases) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var statusMenuPicker: some View {
        Picker(
            String(localized: "mcp.audit.status_filter", defaultValue: "Status", table: "AuxViews"),
            selection: $store.auditStatusFilter
        ) {
            ForEach(MCPAuditStatusFilter.allCases) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }

    private var utilityButtons: some View {
        HStack(spacing: RackSpacing.xs) {
            Button {
                store.refreshAuditLogOnly()
            } label: {
                Label(
                    String(localized: "mcp.audit.refresh", defaultValue: "Refresh Log", table: "AuxViews"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                store.copyAuditLogSummary()
            } label: {
                Label(
                    String(localized: "mcp.audit.copy_log", defaultValue: "Copy Log", table: "AuxViews"),
                    systemImage: "doc.on.doc"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.filteredAuditLogItems.isEmpty)

            Button {
                store.revealMCPLogInFinder()
            } label: {
                Label(
                    String(
                        localized: "aux.common.reveal_in_finder", defaultValue: "Reveal in Finder", table: "AuxViews"),
                    systemImage: "folder"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

private struct MCPAuditLogRow: View {
    let item: MCPAuditLogRowItem
    let onCopyEntry: () -> Void
    let onCopyCorrelationID: () -> Void
    let onFilterByTool: () -> Void
    let onRevealLogFile: () -> Void

    private var entry: MCPLogEntry { item.entry }

    var body: some View {
        HStack(alignment: .top, spacing: RackSpacing.sm) {
            Image(systemName: entry.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(entry.ok ? RackSemanticColor.success : RackSemanticColor.destructive)
                .padding(.top, 2)
                .accessibilityLabel(
                    entry.ok
                        ? String(localized: "mcp.audit.filter.ok", defaultValue: "Succeeded", table: "AuxViews")
                        : String(localized: "mcp.audit.filter.errors", defaultValue: "Errors", table: "AuxViews")
                )

            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                HStack(spacing: RackSpacing.xs) {
                    Text(entry.tool)
                        .font(.caption.monospaced().weight(.semibold))

                    if let errorCode = entry.errorCode, !entry.ok {
                        RackStatusBadge(errorCode, tone: .destructive, systemImage: "exclamationmark.octagon")
                    }

                    if entry.truncated {
                        RackStatusBadge(
                            String(
                                localized: "mcp.audit.truncated_badge",
                                defaultValue: "Truncated",
                                table: "AuxViews"
                            ),
                            tone: .warning,
                            systemImage: "scissors"
                        )
                    }

                    Text(verbatim: "\(entry.durationMS) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Spacer(minLength: RackSpacing.xs)

                    Text(String(entry.correlationID.uuidString.lowercased().prefix(8)))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)

                    Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(item.redactedSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xs)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
        .contextMenu {
            Button(action: onCopyEntry) {
                Label(
                    String(localized: "mcp.audit.copy_entry", defaultValue: "Copy Log Entry", table: "AuxViews"),
                    systemImage: "doc.on.doc"
                )
            }

            Button(action: onCopyCorrelationID) {
                Label(
                    String(localized: "mcp.audit.copy_cid", defaultValue: "Copy Correlation ID", table: "AuxViews"),
                    systemImage: "number"
                )
            }

            Button(action: onFilterByTool) {
                Label(
                    String(
                        localized: "mcp.audit.filter_by_tool", defaultValue: "Filter by This Tool", table: "AuxViews"),
                    systemImage: "line.3.horizontal.decrease.circle"
                )
            }

            Divider()

            Button(action: onRevealLogFile) {
                Label(
                    String(
                        localized: "aux.common.reveal_in_finder", defaultValue: "Reveal in Finder", table: "AuxViews"),
                    systemImage: "folder"
                )
            }
        }
    }
}

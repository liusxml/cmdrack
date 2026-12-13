import SwiftUI

/// Section 4: Read-only reference documentation for CmdRack's 4 embedded MCP tools.
///
/// Collapsed by default using `DisclosureGroup` rows to minimize visual noise while keeping every
/// tool contract one click away. Uses strict 5-tone `RackStatusBadge` (zero `.blue`).
struct MCPToolsReferenceCard: View {
    let tools: [MCPToolDocSpec]

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "mcp.tools.title",
                defaultValue: "Embedded MCP Server Surface (4 Tools · 0 Resources)",
                table: "AuxViews"
            ),
            systemImage: "wrench.and.screwdriver.fill",
            subtitle: String(
                localized: "mcp.tools.budget_badge",
                defaultValue: "Schema < 1,000 tokens · Response <= 8 KB · No sudo",
                table: "AuxViews"
            )
        ) {
            VStack(spacing: RackSpacing.xs) {
                ForEach(tools) { tool in
                    MCPToolDisclosureRow(tool: tool)
                }
            }
        }
    }
}

private struct MCPToolDisclosureRow: View {
    let tool: MCPToolDocSpec
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                Text(tool.parametersSummary)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                Text(tool.description)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(tool.outputContract)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, RackSpacing.xs)
        } label: {
            HStack(spacing: RackSpacing.xs) {
                Text(tool.name)
                    .font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: RackSpacing.xs)

                RackStatusBadge(
                    tool.readOnlyHint
                        ? String(localized: "mcp.tools.badge.readonly", defaultValue: "readOnly", table: "AuxViews")
                        : String(localized: "mcp.tools.badge.plan_only", defaultValue: "planOnly", table: "AuxViews"),
                    tone: tool.readOnlyHint ? .success : .accent,
                    systemImage: tool.readOnlyHint ? "eye" : "doc.text.magnifyingglass"
                )
            }
            .contentShape(Rectangle())
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xs)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
    }
}

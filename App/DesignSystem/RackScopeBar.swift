import SwiftUI

/// Single-row compact scope filter bar (`36–40 pt` total height) for filterable workspaces
/// (`Apps · brew` and `Quick Launch`).
///
/// Visual pills remain compact (`26–28 pt`) while each chip expands its invisible hit target
/// via `.rackTouchHitTarget()` (`>= 36×36 pt`) with `>= 8 pt` (`RackSpacing.xs`) spacing.
/// On narrow (`920 pt`) windows, chips scroll horizontally without wrapping or clipping.
struct RackScopeBar<Item: Identifiable & Hashable, Trailing: View>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    let count: (Item) -> Int?
    let accessibilityID: (Item) -> String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        items: [Item],
        selection: Binding<Item>,
        title: @escaping (Item) -> String,
        count: @escaping (Item) -> Int? = { _ in nil },
        accessibilityID: @escaping (Item) -> String? = { _ in nil },
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.items = items
        self._selection = selection
        self.title = title
        self.count = count
        self.accessibilityID = accessibilityID
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: RackSpacing.xs) {
                    ForEach(items) { item in
                        RackScopeChip(
                            title: title(item),
                            count: count(item),
                            isSelected: selection == item,
                            accessibilityID: accessibilityID(item),
                            onSelect: {
                                if selection != item {
                                    selection = item
                                }
                            }
                        )
                    }
                }
            }

            trailing()
        }
        .padding(.horizontal, RackSpacing.lg)
        .frame(minHeight: 38)
    }
}

extension RackScopeBar where Trailing == EmptyView {
    init(
        items: [Item],
        selection: Binding<Item>,
        title: @escaping (Item) -> String,
        count: @escaping (Item) -> Int? = { _ in nil },
        accessibilityID: @escaping (Item) -> String? = { _ in nil }
    ) {
        self.init(
            items: items,
            selection: selection,
            title: title,
            count: count,
            accessibilityID: accessibilityID,
            trailing: { EmptyView() }
        )
    }
}

private struct RackScopeChip: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let title: String
    let count: Int?
    let isSelected: Bool
    let accessibilityID: String?
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: RackSpacing.xxs) {
                Text(title)
                    .font(isSelected ? .callout.weight(.semibold) : .callout)
                    .lineLimit(1)

                if let count {
                    Text(count, format: .number)
                        .font(RackTypography.badge)
                        .foregroundStyle(isSelected ? RackSemanticColor.accent : .secondary)
                }
            }
            .foregroundStyle(isSelected ? RackSemanticColor.accent : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                isSelected
                    ? RackSemanticTone.accent.backgroundTint(contrast: colorSchemeContrast)
                    : Color(nsColor: .quaternaryLabelColor).opacity(colorSchemeContrast == .increased ? 0.24 : 0.14),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    isSelected
                        ? RackSemanticTone.accent.borderColor(
                            contrast: colorSchemeContrast,
                            differentiateWithoutColor: differentiateWithoutColor
                        )
                        : RackSurface.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: isSelected && (colorSchemeContrast == .increased || differentiateWithoutColor)
                        ? 1.25
                        : RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                )
            }
            .rackTouchHitTarget()
        }
        .buttonStyle(RackPlainPressButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID ?? "")
    }
}

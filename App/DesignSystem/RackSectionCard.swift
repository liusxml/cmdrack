import SwiftUI

/// Standard L1 grouped content card (`16 pt` padding, `12 pt` continuous radius, contrast-aware hairline border).
///
/// Always renders on an opaque/subtle L1 control surface — never applies Liquid Glass.
struct RackSectionCard<Trailing: View, Content: View>: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let title: String?
    let systemImage: String?
    let subtitle: String?
    let contentSpacing: CGFloat
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        title: String? = nil,
        systemImage: String? = nil,
        subtitle: String? = nil,
        contentSpacing: CGFloat = RackSpacing.sm,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.contentSpacing = contentSpacing
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: contentSpacing) {
            if let title {
                RackSectionCardHeader(
                    title: title,
                    systemImage: systemImage,
                    subtitle: subtitle,
                    trailing: trailing
                )
            }

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(RackSpacing.md)
        .background(RackSurface.cardFill(contrast: colorSchemeContrast), in: RackRadius.cardShape)
        .overlay {
            RackRadius.cardShape.strokeBorder(
                RackSurface.cardBorder(contrast: colorSchemeContrast),
                lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
            )
        }
    }
}

extension RackSectionCard where Trailing == EmptyView {
    init(
        title: String? = nil,
        systemImage: String? = nil,
        subtitle: String? = nil,
        contentSpacing: CGFloat = RackSpacing.sm,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            subtitle: subtitle,
            contentSpacing: contentSpacing,
            trailing: { EmptyView() },
            content: content
        )
    }
}

private struct RackSectionCardHeader<Trailing: View>: View {
    let title: String
    let systemImage: String?
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.xs) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                        .font(RackTypography.sectionTitle)
                        .foregroundStyle(.primary)
                } else {
                    Text(title)
                        .font(RackTypography.sectionTitle)
                        .foregroundStyle(.primary)
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: RackSpacing.xs)

            trailing()
        }
    }
}

struct RackSectionCardSurfaceModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RackSurface.cardFill(contrast: colorSchemeContrast), in: RackRadius.cardShape)
            .overlay {
                RackRadius.cardShape.strokeBorder(
                    RackSurface.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                )
            }
    }
}

extension View {
    /// Applies the canonical L1 section-card surface and contrast-aware border.
    func rackSectionCardSurface(padding: CGFloat = RackSpacing.md) -> some View {
        modifier(RackSectionCardSurfaceModifier(padding: padding))
    }
}

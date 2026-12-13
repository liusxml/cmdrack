import SwiftUI

/// Unified macOS modal sheet scaffold shared across CmdRack's 12 modal sheets.
///
/// Layout grammar:
/// 1. Standard Header: semantic SF Symbol + `.headline` title + optional subtitle/path + optional trailing badge.
/// 2. Adaptive Body: vertically scrollable by default (`scrollsBody = true`), or non-scrolling (`scrollsBody = false`)
///    when the body already hosts a `List` or `Form` to avoid nested vertical `ScrollView`s.
/// 3. Standard macOS Footer: left `Cancel` (`.cancelAction`), optional secondary footer controls, and rightmost
///    single primary/destructive action (`.defaultAction`) with Category A native button sizing and `>= 8 pt` spacing.
struct RackSheetScaffold<HeaderTrailing: View, SecondaryFooter: View, BodyContent: View>: View {
    let title: String
    let subtitle: String?
    let isMonospacedSubtitle: Bool
    let systemImage: String
    let tone: RackSemanticTone
    let scrollsBody: Bool
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let minHeight: CGFloat?
    let idealHeight: CGFloat?
    let cancelTitle: String
    let cancelAccessibilityID: String?
    let isCancelDisabled: Bool
    let onCancel: () -> Void
    let primaryTitle: String?
    let primaryRole: ButtonRole?
    let primaryAccessibilityID: String?
    let isPrimaryDisabled: Bool
    let isSubmitting: Bool
    let onPrimary: (() -> Void)?
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let secondaryFooter: () -> SecondaryFooter
    @ViewBuilder let bodyContent: () -> BodyContent

    init(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        systemImage: String,
        tone: RackSemanticTone = .accent,
        scrollsBody: Bool = true,
        minWidth: CGFloat = 520,
        idealWidth: CGFloat = 600,
        minHeight: CGFloat? = 320,
        idealHeight: CGFloat? = nil,
        cancelTitle: String = String(localized: "common.cancel", defaultValue: "Cancel"),
        cancelAccessibilityID: String? = nil,
        isCancelDisabled: Bool = false,
        onCancel: @escaping () -> Void,
        primaryTitle: String? = nil,
        primaryRole: ButtonRole? = nil,
        primaryAccessibilityID: String? = nil,
        isPrimaryDisabled: Bool = false,
        isSubmitting: Bool = false,
        onPrimary: (() -> Void)? = nil,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
        @ViewBuilder secondaryFooter: @escaping () -> SecondaryFooter,
        @ViewBuilder body: @escaping () -> BodyContent
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isMonospacedSubtitle = isMonospacedSubtitle
        self.systemImage = systemImage
        self.tone = tone
        self.scrollsBody = scrollsBody
        self.minWidth = minWidth
        self.idealWidth = idealWidth
        self.minHeight = minHeight
        self.idealHeight = idealHeight
        self.cancelTitle = cancelTitle
        self.cancelAccessibilityID = cancelAccessibilityID
        self.isCancelDisabled = isCancelDisabled
        self.onCancel = onCancel
        self.primaryTitle = primaryTitle
        self.primaryRole = primaryRole
        self.primaryAccessibilityID = primaryAccessibilityID
        self.isPrimaryDisabled = isPrimaryDisabled
        self.isSubmitting = isSubmitting
        self.onPrimary = onPrimary
        self.headerTrailing = headerTrailing
        self.secondaryFooter = secondaryFooter
        self.bodyContent = body
    }

    var body: some View {
        VStack(spacing: 0) {
            RackSheetHeader(
                title: title,
                subtitle: subtitle,
                isMonospacedSubtitle: isMonospacedSubtitle,
                systemImage: systemImage,
                tone: tone,
                trailing: headerTrailing
            )

            Divider()

            if scrollsBody {
                ScrollView {
                    bodyContent()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(RackSpacing.lg)
                }
            } else {
                bodyContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(RackSpacing.lg)
            }

            Divider()

            RackSheetFooter(
                cancelTitle: cancelTitle,
                cancelAccessibilityID: cancelAccessibilityID,
                isCancelDisabled: isCancelDisabled,
                onCancel: onCancel,
                primaryTitle: primaryTitle,
                primaryRole: primaryRole,
                primaryAccessibilityID: primaryAccessibilityID,
                isPrimaryDisabled: isPrimaryDisabled,
                isSubmitting: isSubmitting,
                onPrimary: onPrimary,
                secondaryFooter: secondaryFooter
            )
        }
        .frame(
            minWidth: minWidth,
            idealWidth: idealWidth,
            minHeight: minHeight,
            idealHeight: idealHeight
        )
    }
}

extension RackSheetScaffold where HeaderTrailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        systemImage: String,
        tone: RackSemanticTone = .accent,
        scrollsBody: Bool = true,
        minWidth: CGFloat = 520,
        idealWidth: CGFloat = 600,
        minHeight: CGFloat? = 320,
        idealHeight: CGFloat? = nil,
        cancelTitle: String = String(localized: "common.cancel", defaultValue: "Cancel"),
        cancelAccessibilityID: String? = nil,
        isCancelDisabled: Bool = false,
        onCancel: @escaping () -> Void,
        primaryTitle: String? = nil,
        primaryRole: ButtonRole? = nil,
        primaryAccessibilityID: String? = nil,
        isPrimaryDisabled: Bool = false,
        isSubmitting: Bool = false,
        onPrimary: (() -> Void)? = nil,
        @ViewBuilder secondaryFooter: @escaping () -> SecondaryFooter,
        @ViewBuilder body: @escaping () -> BodyContent
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isMonospacedSubtitle: isMonospacedSubtitle,
            systemImage: systemImage,
            tone: tone,
            scrollsBody: scrollsBody,
            minWidth: minWidth,
            idealWidth: idealWidth,
            minHeight: minHeight,
            idealHeight: idealHeight,
            cancelTitle: cancelTitle,
            cancelAccessibilityID: cancelAccessibilityID,
            isCancelDisabled: isCancelDisabled,
            onCancel: onCancel,
            primaryTitle: primaryTitle,
            primaryRole: primaryRole,
            primaryAccessibilityID: primaryAccessibilityID,
            isPrimaryDisabled: isPrimaryDisabled,
            isSubmitting: isSubmitting,
            onPrimary: onPrimary,
            headerTrailing: { EmptyView() },
            secondaryFooter: secondaryFooter,
            body: body
        )
    }
}

extension RackSheetScaffold where SecondaryFooter == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        systemImage: String,
        tone: RackSemanticTone = .accent,
        scrollsBody: Bool = true,
        minWidth: CGFloat = 520,
        idealWidth: CGFloat = 600,
        minHeight: CGFloat? = 320,
        idealHeight: CGFloat? = nil,
        cancelTitle: String = String(localized: "common.cancel", defaultValue: "Cancel"),
        cancelAccessibilityID: String? = nil,
        isCancelDisabled: Bool = false,
        onCancel: @escaping () -> Void,
        primaryTitle: String? = nil,
        primaryRole: ButtonRole? = nil,
        primaryAccessibilityID: String? = nil,
        isPrimaryDisabled: Bool = false,
        isSubmitting: Bool = false,
        onPrimary: (() -> Void)? = nil,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
        @ViewBuilder body: @escaping () -> BodyContent
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isMonospacedSubtitle: isMonospacedSubtitle,
            systemImage: systemImage,
            tone: tone,
            scrollsBody: scrollsBody,
            minWidth: minWidth,
            idealWidth: idealWidth,
            minHeight: minHeight,
            idealHeight: idealHeight,
            cancelTitle: cancelTitle,
            cancelAccessibilityID: cancelAccessibilityID,
            isCancelDisabled: isCancelDisabled,
            onCancel: onCancel,
            primaryTitle: primaryTitle,
            primaryRole: primaryRole,
            primaryAccessibilityID: primaryAccessibilityID,
            isPrimaryDisabled: isPrimaryDisabled,
            isSubmitting: isSubmitting,
            onPrimary: onPrimary,
            headerTrailing: headerTrailing,
            secondaryFooter: { EmptyView() },
            body: body
        )
    }
}

extension RackSheetScaffold where HeaderTrailing == EmptyView, SecondaryFooter == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        systemImage: String,
        tone: RackSemanticTone = .accent,
        scrollsBody: Bool = true,
        minWidth: CGFloat = 520,
        idealWidth: CGFloat = 600,
        minHeight: CGFloat? = 320,
        idealHeight: CGFloat? = nil,
        cancelTitle: String = String(localized: "common.cancel", defaultValue: "Cancel"),
        cancelAccessibilityID: String? = nil,
        isCancelDisabled: Bool = false,
        onCancel: @escaping () -> Void,
        primaryTitle: String? = nil,
        primaryRole: ButtonRole? = nil,
        primaryAccessibilityID: String? = nil,
        isPrimaryDisabled: Bool = false,
        isSubmitting: Bool = false,
        onPrimary: (() -> Void)? = nil,
        @ViewBuilder body: @escaping () -> BodyContent
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isMonospacedSubtitle: isMonospacedSubtitle,
            systemImage: systemImage,
            tone: tone,
            scrollsBody: scrollsBody,
            minWidth: minWidth,
            idealWidth: idealWidth,
            minHeight: minHeight,
            idealHeight: idealHeight,
            cancelTitle: cancelTitle,
            cancelAccessibilityID: cancelAccessibilityID,
            isCancelDisabled: isCancelDisabled,
            onCancel: onCancel,
            primaryTitle: primaryTitle,
            primaryRole: primaryRole,
            primaryAccessibilityID: primaryAccessibilityID,
            isPrimaryDisabled: isPrimaryDisabled,
            isSubmitting: isSubmitting,
            onPrimary: onPrimary,
            headerTrailing: { EmptyView() },
            secondaryFooter: { EmptyView() },
            body: body
        )
    }
}

private struct RackSheetHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let isMonospacedSubtitle: Bool
    let systemImage: String
    let tone: RackSemanticTone
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.sm) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tone.foregroundColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(RackTypography.sectionTitle)
                    .foregroundStyle(.primary)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(isMonospacedSubtitle ? RackTypography.code : .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isMonospacedSubtitle ? 1 : 2)
                        .truncationMode(isMonospacedSubtitle ? .middle : .tail)
                        .fixedSize(horizontal: false, vertical: !isMonospacedSubtitle)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: RackSpacing.xs)

            trailing()
        }
        .padding(.horizontal, RackSpacing.lg)
        .padding(.vertical, RackSpacing.md)
    }
}

private struct RackSheetFooter<SecondaryFooter: View>: View {
    let cancelTitle: String
    let cancelAccessibilityID: String?
    let isCancelDisabled: Bool
    let onCancel: () -> Void
    let primaryTitle: String?
    let primaryRole: ButtonRole?
    let primaryAccessibilityID: String?
    let isPrimaryDisabled: Bool
    let isSubmitting: Bool
    let onPrimary: (() -> Void)?
    @ViewBuilder let secondaryFooter: () -> SecondaryFooter

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.xs) {
            Button(cancelTitle, action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .keyboardShortcut(.cancelAction)
                .disabled(isCancelDisabled)
                .accessibilityIdentifier(cancelAccessibilityID ?? "")

            Spacer(minLength: RackSpacing.sm)

            secondaryFooter()

            if let primaryTitle, let onPrimary {
                Button(role: primaryRole, action: onPrimary) {
                    HStack(spacing: RackSpacing.xs) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(primaryTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .keyboardShortcut(.defaultAction)
                .disabled(isPrimaryDisabled || isSubmitting)
                .accessibilityIdentifier(primaryAccessibilityID ?? "")
            }
        }
        .padding(.horizontal, RackSpacing.lg)
        .padding(.vertical, RackSpacing.sm)
    }
}

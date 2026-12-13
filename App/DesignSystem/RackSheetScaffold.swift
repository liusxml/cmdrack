import SwiftUI

/// Standard width and height constraints for `RackSheetScaffold`.
struct RackSheetSizing: Sendable, Equatable {
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let minHeight: CGFloat?
    let idealHeight: CGFloat?

    init(
        minWidth: CGFloat = 520,
        idealWidth: CGFloat = 600,
        minHeight: CGFloat? = 320,
        idealHeight: CGFloat? = nil
    ) {
        self.minWidth = minWidth
        self.idealWidth = idealWidth
        self.minHeight = minHeight
        self.idealHeight = idealHeight
    }

    static let compact = RackSheetSizing(minWidth: 460, idealWidth: 500, minHeight: 260)
    static let standard = RackSheetSizing(minWidth: 520, idealWidth: 600, minHeight: 320)
    static let wide = RackSheetSizing(minWidth: 620, idealWidth: 700, minHeight: 420)
}

/// Configuration for the left-aligned cancel/dismiss action in `RackSheetScaffold`.
struct RackSheetCancelAction {
    let title: String
    let accessibilityID: String?
    let isDisabled: Bool
    let action: () -> Void

    init(
        _ title: String = String(localized: "common.cancel", defaultValue: "Cancel"),
        accessibilityID: String? = nil,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.accessibilityID = accessibilityID
        self.isDisabled = isDisabled
        self.action = action
    }
}

/// Configuration for the rightmost primary or destructive action in `RackSheetScaffold`.
struct RackSheetPrimaryAction {
    let title: String
    let role: ButtonRole?
    let accessibilityID: String?
    let isDisabled: Bool
    let isSubmitting: Bool
    let isDefaultAction: Bool
    let action: () -> Void

    init(
        _ title: String,
        role: ButtonRole? = nil,
        accessibilityID: String? = nil,
        isDisabled: Bool = false,
        isSubmitting: Bool = false,
        isDefaultAction: Bool? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.role = role
        self.accessibilityID = accessibilityID
        self.isDisabled = isDisabled
        self.isSubmitting = isSubmitting
        self.isDefaultAction = isDefaultAction ?? (role != .destructive)
        self.action = action
    }
}

/// Shared non-generic configuration carried across `RackSheetScaffold` builder transforms.
private struct RackSheetConfig {
    let title: String
    let subtitle: String?
    let isMonospacedSubtitle: Bool
    let systemImage: String
    let tone: RackSemanticTone
    let scrollsBody: Bool
    let sizing: RackSheetSizing
    let cancel: RackSheetCancelAction
    let primary: RackSheetPrimaryAction?
}

/// Unified macOS modal sheet scaffold shared across CmdRack's 12 modal sheets.
///
/// Layout grammar:
/// 1. Standard Header: semantic SF Symbol + `.headline` title + optional subtitle/path + optional trailing badge.
/// 2. Adaptive Body: vertically scrollable by default (`scrollsBody = true`), or non-scrolling (`scrollsBody = false`)
///    when the body already hosts a `List` or `Form` to avoid nested vertical `ScrollView`s.
/// 3. Standard macOS Footer: left `Cancel` (`.cancelAction`), optional secondary footer controls, and rightmost
///    single primary/destructive action (`.defaultAction`) with Category A native button sizing and `>= 8 pt` spacing.
///
/// Attach optional slots via `.headerTrailing { ... }`, `.subHeader { ... }`, and `.secondaryFooter { ... }`.
struct RackSheetScaffold<HeaderTrailing: View, SubHeader: View, SecondaryFooter: View, BodyContent: View>: View {
    private let config: RackSheetConfig
    private let headerTrailingContent: () -> HeaderTrailing
    private let subHeaderContent: () -> SubHeader
    private let secondaryFooterContent: () -> SecondaryFooter
    private let bodyContent: () -> BodyContent

    fileprivate init(
        config: RackSheetConfig,
        headerTrailing: @escaping () -> HeaderTrailing,
        subHeader: @escaping () -> SubHeader,
        secondaryFooter: @escaping () -> SecondaryFooter,
        body: @escaping () -> BodyContent
    ) {
        self.config = config
        self.headerTrailingContent = headerTrailing
        self.subHeaderContent = subHeader
        self.secondaryFooterContent = secondaryFooter
        self.bodyContent = body
    }

    var body: some View {
        VStack(spacing: 0) {
            RackSheetHeader(
                title: config.title,
                subtitle: config.subtitle,
                isMonospacedSubtitle: config.isMonospacedSubtitle,
                systemImage: config.systemImage,
                tone: config.tone,
                trailing: headerTrailingContent
            )

            Divider()

            if SubHeader.self != EmptyView.self {
                subHeaderContent()
                Divider()
            }

            if config.scrollsBody {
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
                cancel: config.cancel,
                primary: config.primary,
                secondaryFooter: secondaryFooterContent
            )
        }
        .frame(
            minWidth: config.sizing.minWidth,
            idealWidth: config.sizing.idealWidth,
            minHeight: config.sizing.minHeight,
            idealHeight: config.sizing.idealHeight
        )
    }

    /// Attaches a trailing badge or metadata view to the sheet header.
    func headerTrailing<NewTrailing: View>(
        @ViewBuilder _ content: @escaping () -> NewTrailing
    ) -> RackSheetScaffold<NewTrailing, SubHeader, SecondaryFooter, BodyContent> {
        RackSheetScaffold<NewTrailing, SubHeader, SecondaryFooter, BodyContent>(
            config: config,
            headerTrailing: content,
            subHeader: subHeaderContent,
            secondaryFooter: secondaryFooterContent,
            body: bodyContent
        )
    }

    /// Attaches an edge-to-edge sub-header strip (such as a multi-step stepper bar) between the
    /// header divider and the scrollable sheet body.
    func subHeader<NewSubHeader: View>(
        @ViewBuilder _ content: @escaping () -> NewSubHeader
    ) -> RackSheetScaffold<HeaderTrailing, NewSubHeader, SecondaryFooter, BodyContent> {
        RackSheetScaffold<HeaderTrailing, NewSubHeader, SecondaryFooter, BodyContent>(
            config: config,
            headerTrailing: headerTrailingContent,
            subHeader: content,
            secondaryFooter: secondaryFooterContent,
            body: bodyContent
        )
    }

    /// Attaches optional secondary controls between `Cancel` and the primary button in the sheet footer.
    func secondaryFooter<NewFooter: View>(
        @ViewBuilder _ content: @escaping () -> NewFooter
    ) -> RackSheetScaffold<HeaderTrailing, SubHeader, NewFooter, BodyContent> {
        RackSheetScaffold<HeaderTrailing, SubHeader, NewFooter, BodyContent>(
            config: config,
            headerTrailing: headerTrailingContent,
            subHeader: subHeaderContent,
            secondaryFooter: content,
            body: bodyContent
        )
    }
}

extension RackSheetScaffold where HeaderTrailing == EmptyView, SubHeader == EmptyView, SecondaryFooter == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        systemImage: String,
        tone: RackSemanticTone = .accent,
        scrollsBody: Bool = true,
        sizing: RackSheetSizing = .standard,
        cancel: RackSheetCancelAction,
        primary: RackSheetPrimaryAction? = nil,
        @ViewBuilder body: @escaping () -> BodyContent
    ) {
        self.init(
            config: RackSheetConfig(
                title: title,
                subtitle: subtitle,
                isMonospacedSubtitle: isMonospacedSubtitle,
                systemImage: systemImage,
                tone: tone,
                scrollsBody: scrollsBody,
                sizing: sizing,
                cancel: cancel,
                primary: primary
            ),
            headerTrailing: { EmptyView() },
            subHeader: { EmptyView() },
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
    let cancel: RackSheetCancelAction
    let primary: RackSheetPrimaryAction?
    @ViewBuilder let secondaryFooter: () -> SecondaryFooter

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.xs) {
            Button(cancel.title, action: cancel.action)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .keyboardShortcut(.cancelAction)
                .disabled(cancel.isDisabled)
                .accessibilityIdentifier(cancel.accessibilityID ?? "")

            Spacer(minLength: RackSpacing.sm)

            secondaryFooter()

            if let primary {
                if primary.isDefaultAction {
                    primaryButton(primary)
                        .keyboardShortcut(.defaultAction)
                } else {
                    primaryButton(primary)
                }
            }
        }
        .padding(.horizontal, RackSpacing.lg)
        .padding(.vertical, RackSpacing.sm)
    }

    private func primaryButton(_ primary: RackSheetPrimaryAction) -> some View {
        Button(role: primary.role, action: primary.action) {
            HStack(spacing: RackSpacing.xs) {
                if primary.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(primary.title)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .disabled(primary.isDisabled || primary.isSubmitting)
        .accessibilityIdentifier(primary.accessibilityID ?? "")
    }
}

import AppKit
import SwiftUI

// MARK: - 4pt Spacing Grid

/// Canonical 4 pt spacing scale used across all CmdRack views and design-system components.
enum RackSpacing {
    /// 4 pt — compact label inner spacing and primary/secondary text line spacing.
    static let xxs: CGFloat = 4
    /// 8 pt — icon-to-text spacing and minimum safe gap between adjacent interactive controls.
    static let xs: CGFloat = 8
    /// 12 pt — control bar spacing, compact card padding, and grid column gutters.
    static let sm: CGFloat = 12
    /// 16 pt — standard `RackSectionCard` padding and list column horizontal margins.
    static let md: CGFloat = 16
    /// 20 pt — primary scroll canvas margins, page-level vertical rhythm, and sheet padding.
    static let lg: CGFloat = 20
    /// 24 pt — prominent section separation and onboarding/empty-state margins.
    static let xl: CGFloat = 24
    /// 32 pt — generous centered onboarding and empty-state breathing room.
    static let xxl: CGFloat = 32
}

// MARK: - Continuous Corner Radii

/// Standard continuous corner radii for non-edge-hugging content surfaces.
/// Edge-hugging chrome (e.g. `QuickLauncherPanelView` selection/footer) pairs outer `.containerShape`
/// with native `ConcentricRectangle`.
enum RackRadius {
    /// 8 pt — code/diff containers, inset banners, and compact input surfaces.
    static let control: CGFloat = 8
    /// 10 pt — row highlights and floating control pills.
    static let row: CGFloat = 10
    /// 12 pt — standard content cards (`RackSectionCard`).
    static let card: CGFloat = 12
    /// 18 pt — floating panel outer frame (`QuickLauncherPanelView`).
    static let panel: CGFloat = 18

    static var controlShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: control, style: .continuous)
    }

    static var rowShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: row, style: .continuous)
    }

    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: card, style: .continuous)
    }

    static var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: panel, style: .continuous)
    }
}

// MARK: - Semantic Color Palette (Strict 5-Tone System)

/// Semantic colors respecting the user's macOS system accent and Graphite appearance.
enum RackSemanticColor {
    static var accent: Color { .accentColor }
    static let success: Color = .green
    static let warning: Color = .orange
    static let destructive: Color = .red
    static let neutral: Color = .secondary
}

/// Five semantic visual tones shared by banners, status badges, and metadata indicators.
enum RackSemanticTone: String, Sendable, Equatable, Hashable, CaseIterable {
    case accent
    case success
    case warning
    case destructive
    case neutral

    var foregroundColor: Color {
        switch self {
        case .accent:
            RackSemanticColor.accent
        case .success:
            RackSemanticColor.success
        case .warning:
            RackSemanticColor.warning
        case .destructive:
            RackSemanticColor.destructive
        case .neutral:
            RackSemanticColor.neutral
        }
    }

    var defaultSymbolName: String {
        switch self {
        case .accent:
            "info.circle.fill"
        case .success:
            "checkmark.circle.fill"
        case .warning:
            "exclamationmark.triangle.fill"
        case .destructive:
            "xmark.octagon.fill"
        case .neutral:
            "tag.fill"
        }
    }

    func backgroundTint(contrast: ColorSchemeContrast) -> Color {
        let increased = contrast == .increased
        switch self {
        case .accent:
            return RackSemanticColor.accent.opacity(increased ? 0.22 : 0.14)
        case .success:
            return RackSemanticColor.success.opacity(increased ? 0.20 : 0.12)
        case .warning:
            return RackSemanticColor.warning.opacity(increased ? 0.20 : 0.12)
        case .destructive:
            return RackSemanticColor.destructive.opacity(increased ? 0.18 : 0.10)
        case .neutral:
            return Color(nsColor: .quaternaryLabelColor).opacity(increased ? 0.32 : 0.20)
        }
    }

    func borderColor(contrast: ColorSchemeContrast, differentiateWithoutColor: Bool) -> Color {
        let emphasize = contrast == .increased || differentiateWithoutColor
        switch self {
        case .accent:
            return RackSemanticColor.accent.opacity(emphasize ? 0.55 : 0.24)
        case .success:
            return RackSemanticColor.success.opacity(emphasize ? 0.55 : 0.24)
        case .warning:
            return RackSemanticColor.warning.opacity(emphasize ? 0.58 : 0.26)
        case .destructive:
            return RackSemanticColor.destructive.opacity(emphasize ? 0.58 : 0.26)
        case .neutral:
            return Color(nsColor: .separatorColor).opacity(emphasize ? 0.95 : 0.55)
        }
    }
}

// MARK: - Surface Material Hierarchy (L0–L3)

/// Surface fills and hairline borders enforcing the L0–L3 Liquid Glass boundary.
///
/// - L0: System native window background (compatible with Desktop Tinting; never Liquid Glass).
/// - L1: Grouped content cards (`RackSectionCard`; opaque/subtle control background, never Liquid Glass).
/// - L2: Code, diff, and terminal surfaces (100% opaque `textBackgroundColor`, never Liquid Glass).
/// - L3: Floating navigation and control chrome (system Liquid Glass with solid Reduce Transparency fallback).
enum RackSurface {
    static func borderLineWidth(contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? 1.0 : 0.75
    }

    /// L1 content card fill.
    static func cardFill(contrast: ColorSchemeContrast) -> Color {
        Color(nsColor: .controlBackgroundColor).opacity(contrast == .increased ? 0.92 : 0.68)
    }

    /// L1 content card border.
    static func cardBorder(contrast: ColorSchemeContrast) -> Color {
        contrast == .increased
            ? Color.primary.opacity(0.32)
            : Color(nsColor: .separatorColor).opacity(0.6)
    }

    /// L2 opaque code / diff / terminal fill.
    static var codeFill: Color {
        Color(nsColor: .textBackgroundColor)
    }

    /// L2 code / diff / terminal border.
    static func codeBorder(contrast: ColorSchemeContrast) -> Color {
        contrast == .increased
            ? Color.primary.opacity(0.35)
            : Color(nsColor: .separatorColor)
    }

    /// L3 Reduce Transparency solid fallback fill for floating chrome controls.
    static var reducedTransparencyChromeFill: Color {
        Color(nsColor: .controlBackgroundColor)
    }

    /// L3 Reduce Transparency border for floating chrome controls.
    static func chromeBorder(contrast: ColorSchemeContrast) -> Color {
        contrast == .increased
            ? Color.primary.opacity(0.35)
            : Color(nsColor: .separatorColor)
    }
}

// MARK: - Dynamic Type Typography Roles

/// Semantic Dynamic Type styles (zero fixed `.font(.system(size:))` overrides).
enum RackTypography {
    static let sectionTitle: Font = .headline
    static let rowTitle: Font = .body.weight(.medium)
    static let cardTitle: Font = .subheadline.weight(.semibold)
    static let bodySecondary: Font = .callout
    static let kpiNumber: Font = .title.weight(.bold).monospacedDigit()
    static let badge: Font = .caption.weight(.semibold).monospacedDigit()
    static let keycap: Font = .caption2.weight(.semibold).monospaced()
    static let code: Font = .caption.monospaced()
}

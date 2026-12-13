import SwiftUI

/// Compact keyboard-shortcut cap (e.g. `⌘F`, `↑↓`, `↩`, `ESC`, `⇧⌘T`).
struct RackKeycap: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let keys: String

    init(_ keys: String) {
        self.keys = keys
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text(keys)
            .font(RackTypography.keycap)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(colorSchemeContrast == .increased ? 0.95 : 0.78),
                in: shape
            )
            .overlay {
                shape.strokeBorder(
                    RackSurface.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                )
            }
            .fixedSize()
    }
}

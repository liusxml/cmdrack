import SwiftUI

/// Native macOS empty state built directly on `ContentUnavailableView`.
///
/// Supports an optional single primary recovery action styled with Category A native
/// `.borderedProminent` + `.controlSize(.large)` (no manual `minHeight: 36` label inflation).
struct RackEmptyStateView: View {
    let title: String
    let systemImage: String
    let description: String?
    let actionTitle: String?
    let actionSystemImage: String?
    let actionAccessibilityID: String?
    let onAction: (() -> Void)?

    init(
        title: String,
        systemImage: String,
        description: String? = nil,
        actionTitle: String? = nil,
        actionSystemImage: String? = nil,
        actionAccessibilityID: String? = nil,
        onAction: (() -> Void)? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actionTitle = actionTitle
        self.actionSystemImage = actionSystemImage
        self.actionAccessibilityID = actionAccessibilityID
        self.onAction = onAction
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let description, !description.isEmpty {
                Text(description)
            }
        } actions: {
            if let actionTitle, let onAction {
                Button(action: onAction) {
                    if let actionSystemImage {
                        Label(actionTitle, systemImage: actionSystemImage)
                    } else {
                        Text(actionTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier(actionAccessibilityID ?? "")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

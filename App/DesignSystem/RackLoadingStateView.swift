import SwiftUI

/// Centered loading state with native `ProgressView` and concise secondary caption.
struct RackLoadingStateView: View {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var body: some View {
        VStack(spacing: RackSpacing.sm) {
            ProgressView()
                .controlSize(.regular)

            Text(message)
                .font(RackTypography.bodySecondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(RackSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

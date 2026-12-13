import AppKit
import Foundation
import RackCore
import SwiftUI

// MARK: - Shared Event Bus Subscription Helper

/// Manages a single cancellable `RackEventBus` subscription on the main actor for module stores.
@MainActor
final class AuxEventBusSubscription {
    private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
    }

    var isActive: Bool {
        task != nil
    }

    func ensureStarted(
        on eventBus: RackEventBus,
        force: Bool,
        handler: @escaping @MainActor (RackDomainEvent) async -> Void
    ) {
        guard force || task == nil else { return }
        start(on: eventBus, handler: handler)
    }

    func start(
        on eventBus: RackEventBus,
        handler: @escaping @MainActor (RackDomainEvent) async -> Void
    ) {
        task?.cancel()
        task = Task { @MainActor in
            let stream = await eventBus.subscribe()
            for await event in stream {
                guard !Task.isCancelled else { break }
                await handler(event)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

// MARK: - Shared Pasteboard Utility

@MainActor
enum AuxPasteboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

// MARK: - Shared Feedback Banners & Loading State

struct AuxErrorBanner: View {
    let message: String
    let retryTitle: String
    let onRetry: () -> Void

    init(
        message: String,
        retryTitle: String = String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"),
        onRetry: @escaping () -> Void
    ) {
        self.message = message
        self.retryTitle = retryTitle
        self.onRetry = onRetry
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button(action: onRetry) {
                Text(retryTitle)
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.red.opacity(0.1))
    }
}

struct AuxWarningBanner: View {
    let message: String
    let actionTitle: String
    let isActionDisabled: Bool
    let onAction: () -> Void
    let onDismiss: (() -> Void)?

    init(
        message: String,
        actionTitle: String,
        isActionDisabled: Bool = false,
        onAction: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.message = message
        self.actionTitle = actionTitle
        self.isActionDisabled = isActionDisabled
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button(action: onAction) {
                Text(actionTitle)
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(isActionDisabled)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews")
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }
}

struct AuxStatusBanner: View {
    let message: String
    let actionTitle: String?
    let onAction: (() -> Void)?
    let onDismiss: () -> Void

    init(
        message: String,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.message = message
        self.actionTitle = actionTitle
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(.green.opacity(0.1))
    }
}

struct AuxLoadingStateView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Shared Unified Diff Viewer

struct AuxUnifiedDiffCodeView: View {
    let diffText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(diffText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line)
                    .font(.caption.monospaced())
                    .foregroundStyle(color(for: line))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .background(background(for: line))
            }
        }
        .padding(.vertical, 6)
        .textSelection(.enabled)
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red
        }
        if line.hasPrefix("@@") {
            return .accentColor
        }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green.opacity(0.1)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red.opacity(0.1)
        }
        return .clear
    }
}

// MARK: - Touch-Native Action Button Label & Chrome Pill

struct AuxTouchLabel: View {
    let title: String
    let systemImage: String
    let horizontalPadding: CGFloat

    init(_ title: String, systemImage: String, horizontalPadding: CGFloat = 8) {
        self.title = title
        self.systemImage = systemImage
        self.horizontalPadding = horizontalPadding
    }

    var body: some View {
        Label(title, systemImage: systemImage)
            .frame(minHeight: 36)
            .padding(.horizontal, horizontalPadding)
            .contentShape(Rectangle())
    }
}

struct AuxChromePillModifier: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if reduceTransparency {
            content.background(Color(nsColor: .controlBackgroundColor), in: shape)
        } else {
            content.glassEffect(.regular.interactive(), in: shape)
        }
    }
}

extension View {
    func auxChromePill(reduceTransparency: Bool) -> some View {
        modifier(AuxChromePillModifier(reduceTransparency: reduceTransparency))
    }

    func auxSectionCard() -> some View {
        self
            .padding(16)
            .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    func auxCodeContainer(height: CGFloat) -> some View {
        self
            .frame(height: height)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.75)
            }
    }
}

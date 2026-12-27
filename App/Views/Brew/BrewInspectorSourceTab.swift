import RackCore
import SwiftUI

struct BrewInspectorSourceTab: View {
    let store: BrewStore

    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.md) {
            switch store.selectedSourceState {
            case .idle:
                Button {
                    store.loadRubySourceIfNeeded(force: true)
                } label: {
                    Label(
                        String(
                            localized: "brew.inspector.source.reload",
                            defaultValue: "Reload",
                            table: "BrewInspector"
                        ),
                        systemImage: "arrow.clockwise"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

            case let .loading(previous):
                HStack(spacing: RackSpacing.xs) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        String(
                            localized: "brew.inspector.source.loading",
                            defaultValue: "Loading Ruby source…",
                            table: "BrewInspector"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if let previous {
                    sourceCard(document: previous)
                }

            case let .failed(message, previous):
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: message,
                    actionTitle: String(
                        localized: "brew.inspector.source.reload",
                        defaultValue: "Reload",
                        table: "BrewInspector"
                    ),
                    onAction: { store.loadRubySourceIfNeeded(force: true) }
                )
                if let previous {
                    sourceCard(document: previous)
                }

            case let .loaded(document):
                sourceCard(document: document)
            }
        }
        .onAppear {
            store.loadRubySourceIfNeeded(force: false)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func sourceCard(document: BrewRubySourceDocument) -> some View {
        RackSectionCard(
            title: String(
                localized: "brew.inspector.source.title",
                defaultValue: "Ruby Definition",
                table: "BrewInspector"
            ),
            systemImage: "doc.text"
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RackSpacing.xs) {
                        originBadge(document.origin)
                        digestBadge(isVerified: document.isDigestVerified)
                    }
                    VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                        originBadge(document.origin)
                        digestBadge(isVerified: document.isDigestVerified)
                    }
                }

                Text(document.relativePath)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                HStack(spacing: RackSpacing.xs) {
                    Button {
                        RackPasteboard.copy(document.content)
                        didCopy = true
                        copyResetTask?.cancel()
                        copyResetTask = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            guard !Task.isCancelled else { return }
                            didCopy = false
                        }
                    } label: {
                        Label(
                            didCopy
                                ? String(localized: "brew.action.copied", defaultValue: "Copied", table: "CoreViews")
                                : String(
                                    localized: "brew.inspector.source.copy",
                                    defaultValue: "Copy Source",
                                    table: "BrewInspector"
                                ),
                            systemImage: didCopy ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        store.loadRubySourceIfNeeded(force: true)
                    } label: {
                        Label(
                            String(
                                localized: "brew.inspector.source.reload",
                                defaultValue: "Reload",
                                table: "BrewInspector"
                            ),
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                RackCodeContainer(text: document.content, axes: .horizontal)
            }
        }
    }

    private func originBadge(_ origin: BrewRubySourceOrigin) -> some View {
        let label =
            origin == .localTap
            ? String(localized: "brew.inspector.source.origin.local", defaultValue: "Local Tap", table: "BrewInspector")
            : String(
                localized: "brew.inspector.source.origin.remote",
                defaultValue: "GitHub Raw",
                table: "BrewInspector"
            )
        return RackStatusBadge(
            label,
            tone: .neutral,
            systemImage: origin == .localTap ? "internaldrive" : "globe"
        )
    }

    private func digestBadge(isVerified: Bool) -> some View {
        RackStatusBadge(
            isVerified
                ? String(
                    localized: "brew.inspector.source.sha_verified",
                    defaultValue: "Verified SHA-256",
                    table: "BrewInspector"
                )
                : String(
                    localized: "brew.inspector.source.sha_unverified",
                    defaultValue: "Digest Unavailable",
                    table: "BrewInspector"
                ),
            tone: isVerified ? .success : .warning,
            systemImage: isVerified ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
        )
    }
}

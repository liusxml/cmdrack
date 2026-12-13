import AppKit
import RackCore
import SwiftTerm
import SwiftUI

struct TerminalDrawerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var didCopyCommand = false

    var body: some View {
        let runner = appState.terminalRunner

        VStack(spacing: 0) {
            Divider()

            drawerHeaderChrome(runner: runner)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

            if appState.isTerminalDrawerExpanded {
                VStack(spacing: 0) {
                    if runner.isElevationPromptActive {
                        elevationPromptBanner(runner: runner)
                    }

                    // Content surface: strictly NO Liquid Glass over terminal output.
                    TerminalHostRepresentable(terminalView: runner.terminalView)
                        .frame(minHeight: 220, idealHeight: 250, maxHeight: 320)
                        .background(Color(nsColor: .textBackgroundColor))
                        .overlay(alignment: .top) {
                            Divider()
                        }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("cmdrack.drawer.content")
            }
        }
        .onChange(of: runner.isElevationPromptActive) { _, isActive in
            if isActive {
                appState.expandAndFocusTerminalDrawer()
            }
        }
    }

    // MARK: - Control Chrome Bar (Liquid Glass with Reduce Transparency Fallback)

    @ViewBuilder
    private func drawerHeaderChrome(runner: SwiftTermProcessRunner) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    appState.toggleTerminalDrawer()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appState.isTerminalDrawerExpanded ? "chevron.down" : "chevron.up")
                            .font(.caption.weight(.semibold))
                        Image(systemName: "terminal")
                        Text(String(localized: "drawer.title", defaultValue: "Terminal"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(DrawerChromePillStyle(reduceTransparency: reduceTransparency))
                .accessibilityIdentifier("cmdrack.drawer.toggle")

                statusPill(runner: runner)

                if let commandSummary = runner.currentCommandSummary, !commandSummary.isEmpty {
                    Text(commandSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 8)
                }

                if runner.currentCommandSummary != nil {
                    Button {
                        runner.copyCommandSummaryToPasteboard()
                        didCopyCommand = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopyCommand = false
                        }
                    } label: {
                        Label(
                            didCopyCommand
                                ? String(localized: "drawer.action.copied", defaultValue: "Copied")
                                : String(localized: "drawer.action.copy_cli", defaultValue: "Copy CLI"),
                            systemImage: didCopyCommand ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption.weight(.medium))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(DrawerChromePillStyle(reduceTransparency: reduceTransparency))
                }

                if runner.isRunning || appState.isWorkflowRunning {
                    Button(role: .destructive) {
                        Task { await appState.cancelActiveTask() }
                    } label: {
                        Label(
                            runner.isWaitingForElevatedProcessExit
                                ? String(
                                    localized: "drawer.action.waiting_installer",
                                    defaultValue: "Waiting for Installer…"
                                )
                                : String(localized: "drawer.action.cancel", defaultValue: "Cancel (⌘.)"),
                            systemImage: runner.isWaitingForElevatedProcessExit ? "hourglass" : "stop.circle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(runner.isWaitingForElevatedProcessExit ? .orange : .red)
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(runner.isWaitingForElevatedProcessExit)
                    .modifier(DrawerChromePillStyle(reduceTransparency: reduceTransparency))
                    .accessibilityIdentifier("cmdrack.drawer.cancel")
                } else if runner.lastExitCode != nil {
                    Button {
                        runner.clearDisplay()
                    } label: {
                        Label(
                            String(localized: "drawer.action.clear", defaultValue: "Clear"),
                            systemImage: "trash"
                        )
                        .font(.caption.weight(.medium))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(DrawerChromePillStyle(reduceTransparency: reduceTransparency))
                }
            }
        }
    }

    @ViewBuilder
    private func statusPill(runner: SwiftTermProcessRunner) -> some View {
        if runner.isWaitingForElevatedProcessExit {
            Label(
                String(
                    localized: "drawer.status.waiting_elevated",
                    defaultValue: "Waiting for system installer to exit safely"
                ),
                systemImage: "lock.shield.fill"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.orange.opacity(0.14), in: Capsule())
        } else if runner.isElevationPromptActive {
            Label(
                String(localized: "drawer.status.elevation_needed", defaultValue: "Authentication Required"),
                systemImage: "key.fill"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.orange.opacity(0.14), in: Capsule())
        } else if runner.isRunning {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(
                    runner.currentTaskTitle
                        ?? String(localized: "drawer.status.running", defaultValue: "Running…")
                )
                .font(.caption.weight(.medium))
                .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
        } else if let planExecution = appState.activePlanExecution {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(planExecution.currentStepDescription)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
        } else if let exitCode = runner.lastExitCode {
            if runner.lastWasCancelled {
                Label(
                    String(localized: "drawer.status.cancelled", defaultValue: "Cancelled"),
                    systemImage: "xmark.circle"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.orange.opacity(0.12), in: Capsule())
            } else if exitCode == 0 {
                Label(
                    String(localized: "drawer.status.succeeded", defaultValue: "Completed (exit 0)"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.green.opacity(0.12), in: Capsule())
            } else {
                Label(
                    String(localized: "drawer.status.failed", defaultValue: "Exited (\(exitCode))"),
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.red.opacity(0.12), in: Capsule())
            }
        } else {
            Text(String(localized: "drawer.status.idle", defaultValue: "Ready"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: Capsule())
        }
    }

    private func elevationPromptBanner(runner: SwiftTermProcessRunner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            Text(
                String(
                    localized: "drawer.elevation.banner",
                    defaultValue:
                        "Administrator password or Touch ID requested for \(runner.currentTaskTitle ?? "current task"). Authenticate directly in the terminal below (never logged)."
                )
            )
            .font(.caption.weight(.medium))
            Spacer()
            Button {
                runner.focusTerminal()
            } label: {
                Text(String(localized: "drawer.elevation.focus", defaultValue: "Focus Terminal"))
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.orange.opacity(0.14))
    }
}

private struct DrawerChromePillStyle: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        } else {
            content
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct TerminalHostRepresentable: NSViewRepresentable {
    let terminalView: TerminalView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attachTerminal(into: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if terminalView.superview !== nsView {
            attachTerminal(into: nsView)
        }
    }

    private func attachTerminal(into container: NSView) {
        terminalView.removeFromSuperview()
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminalView)
        NSLayoutConstraint.activate([
            terminalView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            terminalView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            terminalView.topAnchor.constraint(equalTo: container.topAnchor),
            terminalView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

#Preview {
    let state = AppState.preview()
    state.isTerminalDrawerExpanded = true
    return TerminalDrawerView()
        .environment(state)
        .frame(width: 780)
}

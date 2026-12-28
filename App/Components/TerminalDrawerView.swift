import AppKit
import RackCore
import SwiftTerm
import SwiftUI

struct TerminalDrawerView: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let availableDetailHeight: CGFloat

    @State private var didCopyCommand = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var dragStartHeight: Double?

    init(availableDetailHeight: CGFloat = 0) {
        self.availableDetailHeight = availableDetailHeight
    }

    private var effectiveMaxHeight: Double {
        guard availableDetailHeight > 0 else {
            return AppShellState.maxTerminalDrawerHeight
        }
        let proportionalCap = Double(availableDetailHeight) * 0.48
        return max(AppShellState.minTerminalDrawerHeight, min(AppShellState.maxTerminalDrawerHeight, proportionalCap))
    }

    private var clampedDrawerHeight: CGFloat {
        let bounded = min(max(appState.terminalDrawerHeight, AppShellState.minTerminalDrawerHeight), effectiveMaxHeight)
        return CGFloat(bounded)
    }

    var body: some View {
        let runner = appState.terminalRunner
        let sessionManager = appState.terminalSessionManager

        VStack(spacing: 0) {
            if appState.isTerminalDrawerExpanded {
                TerminalDrawerResizeHandle(
                    onDragChanged: { deltaY in
                        if dragStartHeight == nil {
                            dragStartHeight = Double(clampedDrawerHeight)
                        }
                        let base = dragStartHeight ?? Double(clampedDrawerHeight)
                        let proposed = base - Double(deltaY)
                        appState.terminalDrawerHeight = min(
                            max(proposed, AppShellState.minTerminalDrawerHeight),
                            effectiveMaxHeight
                        )
                    },
                    onDragEnded: {
                        dragStartHeight = nil
                    },
                    onResetHeight: {
                        let target = min(AppShellState.defaultTerminalDrawerHeight, effectiveMaxHeight)
                        if reduceMotion {
                            appState.terminalDrawerHeight = target
                        } else {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                appState.terminalDrawerHeight = target
                            }
                        }
                    }
                )
            } else {
                Divider()
            }

            TerminalDrawerStatusBar(
                isExpanded: appState.isTerminalDrawerExpanded,
                runner: runner,
                activePlanExecution: appState.activePlanExecution,
                isWorkflowRunning: appState.isWorkflowRunning,
                didCopyCommand: didCopyCommand,
                onToggle: {
                    if reduceMotion {
                        appState.toggleTerminalDrawer()
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            appState.toggleTerminalDrawer()
                        }
                    }
                },
                onCopyCLI: {
                    runner.copyCommandSummaryToPasteboard()
                    didCopyCommand = true
                    copyResetTask?.cancel()
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        didCopyCommand = false
                    }
                },
                onCancel: {
                    Task { await appState.cancelActiveTask() }
                },
                onClear: {
                    runner.clearDisplay()
                },
                onCloseActiveTab: sessionManager.isTaskTabActive
                    ? nil
                    : { sessionManager.closeTab(id: sessionManager.activeTabID) }
            )

            if appState.isTerminalDrawerExpanded {
                VStack(spacing: 0) {
                    TerminalDrawerTabBar(
                        sessionManager: sessionManager,
                        onSelectTab: { id in sessionManager.selectTab(id: id, focus: true) },
                        onCloseTab: { id in sessionManager.closeTab(id: id) }
                    )

                    if runner.isElevationPromptActive {
                        RackInlineBanner(
                            severity: .warning,
                            style: .topStrip,
                            message: String(
                                localized: "drawer.elevation.banner",
                                defaultValue:
                                    "Administrator password or Touch ID requested for \(runner.currentTaskTitle ?? "current task"). Authenticate directly in the terminal below (never logged)."
                            ),
                            symbolName: "lock.fill",
                            actionTitle: String(localized: "drawer.elevation.focus", defaultValue: "Focus Terminal"),
                            onAction: {
                                sessionManager.selectTab(id: TerminalSessionManager.taskTabID, focus: true)
                            }
                        )
                    }

                    // L2 opaque terminal surface: strictly NO Liquid Glass over terminal output.
                    // View-cached AppKit host keeps every TerminalView scrollback buffer alive.
                    TerminalTabHostRepresentable(sessionManager: sessionManager)
                        .id(appState.runtimeGeneration)
                        .frame(height: clampedDrawerHeight)
                        .background(RackSurface.codeFill)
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
        .onChange(of: appState.isTerminalDrawerExpanded) { _, isExpanded in
            if !isExpanded {
                dragStartHeight = nil
            }
        }
        .onDisappear {
            dragStartHeight = nil
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }
}

// MARK: - Low-Noise 36pt Native Status Bar (Total 37pt with 1pt Divider When Collapsed)

private struct TerminalDrawerStatusBar: View {
    let isExpanded: Bool
    let runner: SwiftTermProcessRunner
    let activePlanExecution: ActivePlanExecutionStatus?
    let isWorkflowRunning: Bool
    let didCopyCommand: Bool
    let onToggle: () -> Void
    let onCopyCLI: () -> Void
    let onCancel: () -> Void
    let onClear: () -> Void
    let onCloseActiveTab: (() -> Void)?

    var body: some View {
        HStack(spacing: RackSpacing.xs) {
            Button(action: onToggle) {
                HStack(spacing: RackSpacing.xxs) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: "terminal")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "drawer.title", defaultValue: "Terminal"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, RackSpacing.xs)
                .rackTouchHitTarget()
            }
            .buttonStyle(RackPlainPressButtonStyle())
            .accessibilityIdentifier("cmdrack.drawer.toggle")

            TerminalDrawerStatusIndicator(
                runner: runner,
                activePlanExecution: activePlanExecution
            )

            if let commandSummary = runner.currentCommandSummary, !commandSummary.isEmpty {
                Text(commandSummary)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: RackSpacing.xs)
            }

            if runner.currentCommandSummary != nil {
                Button(action: onCopyCLI) {
                    Label(
                        didCopyCommand
                            ? String(localized: "drawer.action.copied", defaultValue: "Copied")
                            : String(localized: "drawer.action.copy_cli", defaultValue: "Copy CLI"),
                        systemImage: didCopyCommand ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if runner.isRunning || isWorkflowRunning {
                Button(role: runner.isWaitingForElevatedProcessExit ? nil : .destructive, action: onCancel) {
                    Label(
                        runner.isWaitingForElevatedProcessExit
                            ? String(
                                localized: "drawer.action.waiting_installer",
                                defaultValue: "Waiting for Installer…"
                            )
                            : String(localized: "drawer.action.cancel", defaultValue: "Cancel (⌘.)"),
                        systemImage: runner.isWaitingForElevatedProcessExit ? "hourglass" : "stop.circle.fill"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(runner.isWaitingForElevatedProcessExit)
                .accessibilityIdentifier("cmdrack.drawer.cancel")
            } else if runner.lastExitCode != nil {
                Button(action: onClear) {
                    Label(
                        String(localized: "drawer.action.clear", defaultValue: "Clear"),
                        systemImage: "trash"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let onCloseActiveTab {
                Button(action: onCloseActiveTab) {
                    Label(
                        String(
                            localized: "vfox.terminal.tab.close",
                            defaultValue: "Close Tab",
                            table: "VfoxWorkbench"
                        ),
                        systemImage: "xmark.circle"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("cmdrack.drawer.closeActiveTab")
            }
        }
        .padding(.horizontal, RackSpacing.sm)
        .frame(height: 36)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct TerminalDrawerStatusIndicator: View {
    let runner: SwiftTermProcessRunner
    let activePlanExecution: ActivePlanExecutionStatus?

    var body: some View {
        if runner.isWaitingForElevatedProcessExit {
            RackStatusBadge(
                String(
                    localized: "drawer.status.waiting_elevated",
                    defaultValue: "Waiting for system installer to exit safely"
                ),
                tone: .warning,
                systemImage: "lock.shield.fill"
            )
        } else if runner.isElevationPromptActive {
            RackStatusBadge(
                String(localized: "drawer.status.elevation_needed", defaultValue: "Authentication Required"),
                tone: .warning,
                systemImage: "key.fill"
            )
        } else if let runningTitle = activeRunningTitle {
            HStack(spacing: RackSpacing.xxs) {
                ProgressView()
                    .controlSize(.mini)
                Text(runningTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary)
        } else if let exitCode = runner.lastExitCode {
            if runner.lastWasCancelled {
                RackStatusBadge(
                    String(localized: "drawer.status.cancelled", defaultValue: "Cancelled"),
                    tone: .warning,
                    systemImage: "xmark.circle"
                )
            } else if exitCode == 0 {
                RackStatusBadge(
                    String(localized: "drawer.status.succeeded", defaultValue: "Completed (exit 0)"),
                    tone: .success,
                    systemImage: "checkmark.circle.fill"
                )
            } else {
                RackStatusBadge(
                    String(localized: "drawer.status.failed", defaultValue: "Exited (\(exitCode))"),
                    tone: .destructive,
                    systemImage: "exclamationmark.circle.fill"
                )
            }
        } else {
            Text(String(localized: "drawer.status.idle", defaultValue: "Ready"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var activeRunningTitle: String? {
        if runner.isRunning {
            return runner.currentTaskTitle
                ?? String(localized: "drawer.status.running", defaultValue: "Running…")
        }
        return activePlanExecution?.currentStepDescription
    }
}

// MARK: - Top Resize Drag Handle (Expanded State)

private struct TerminalDrawerResizeHandle: View {
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    let onResetHeight: () -> Void

    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .top) {
            Divider()

            Capsule()
                .fill(Color(nsColor: .tertiaryLabelColor).opacity(isHovering ? 0.9 : 0.55))
                .frame(width: 36, height: 3.5)
                .padding(.top, 3.5)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 10)
        .background(Color(nsColor: .windowBackgroundColor))
        .contentShape(Rectangle())
        .help(
            String(
                localized: "drawer.resize.help",
                defaultValue: "Drag to resize terminal drawer. Double-click to reset height."
            )
        )
        .onHover { hovering in
            if hovering != isHovering {
                isHovering = hovering
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }
        }
        .onDisappear {
            if isHovering {
                isHovering = false
                NSCursor.pop()
            }
        }
        .onTapGesture(count: 2) {
            onResetHeight()
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    onDragChanged(value.translation.height)
                }
                .onEnded { _ in
                    onDragEnded()
                }
        )
    }
}

// MARK: - Multi-Tab Bar (Expanded State Only; Collapsed Drawer Stays 37pt)

private struct TerminalDrawerTabBar: View {
    let sessionManager: TerminalSessionManager
    let onSelectTab: (UUID) -> Void
    let onCloseTab: (UUID) -> Void

    private var stoppedLabel: String {
        String(localized: "brewops.services.status.stopped", defaultValue: "Stopped", table: "BrewOps")
    }

    private var closeTabLabel: String {
        String(localized: "vfox.terminal.tab.close", defaultValue: "Close Tab", table: "VfoxWorkbench")
    }

    private var taskRunnerTitle: String {
        String(localized: "vfox.terminal.tab.task_runner", defaultValue: "Task Runner", table: "VfoxWorkbench")
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: RackSpacing.xs) {
                    ForEach(sessionManager.tabs) { tab in
                        let isActive = sessionManager.activeTabID == tab.id
                        let tabTitle = tab.isPinnedTaskSlot ? taskRunnerTitle : tab.title
                        HStack(spacing: RackSpacing.xs) {
                            Button {
                                onSelectTab(tab.id)
                            } label: {
                                HStack(spacing: RackSpacing.xxs) {
                                    Image(systemName: tabSymbol(for: tab))
                                        .font(.caption2)
                                    Text(tabTitle)
                                        .font(.caption.weight(isActive ? .semibold : .regular))
                                        .lineLimit(1)
                                    if tab.isExited {
                                        Text(stoppedLabel)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, RackSpacing.xs)
                                .foregroundStyle(
                                    isActive
                                        ? Color.primary
                                        : (tab.isExited ? Color.secondary.opacity(0.75) : Color.secondary)
                                )
                                .rackTouchHitTarget()
                            }
                            .buttonStyle(RackPlainPressButtonStyle())
                            .accessibilityAddTraits(isActive ? .isSelected : [])
                            .accessibilityValue(Text(verbatim: tab.isExited ? stoppedLabel : ""))
                            .accessibilityIdentifier(
                                tab.isPinnedTaskSlot
                                    ? "cmdrack.drawer.tab.task"
                                    : "cmdrack.drawer.tab.\(tab.id.uuidString.lowercased())"
                            )

                            if !tab.isPinnedTaskSlot {
                                Button {
                                    onCloseTab(tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .rackTouchHitTarget()
                                }
                                .buttonStyle(RackPlainPressButtonStyle())
                                .accessibilityLabel(Text(verbatim: "\(closeTabLabel): \(tabTitle)"))
                            }
                        }
                        .background(
                            isActive ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                }
                .padding(.horizontal, RackSpacing.sm)
                .padding(.vertical, 4)
            }
            .frame(minHeight: 44)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cmdrack.drawer.tabBar")
    }

    private func tabSymbol(for tab: TerminalTabItem) -> String {
        if tab.isPinnedTaskSlot { return "bolt.horizontal.circle" }
        return tab.isExited ? "stop.circle" : "terminal"
    }
}

// MARK: - View-Cached SwiftTerm AppKit Host

private struct TerminalTabHostRepresentable: NSViewRepresentable {
    let sessionManager: TerminalSessionManager

    func makeNSView(context: Context) -> TerminalTabHostNSView {
        let host = TerminalTabHostNSView(frame: .zero)
        sessionManager.attachHostView(host)
        return host
    }

    func updateNSView(_ nsView: TerminalTabHostNSView, context: Context) {
        sessionManager.attachHostView(nsView)
    }
}

#Preview("Terminal Drawer — Collapsed") {
    TerminalDrawerView(availableDetailHeight: 700)
        .environment(AppShellState.preview())
        .frame(width: 780)
}

#Preview("Terminal Drawer — Expanded") {
    let state = AppShellState.preview()
    state.isTerminalDrawerExpanded = true
    return TerminalDrawerView(availableDetailHeight: 700)
        .environment(state)
        .frame(width: 780)
}

import SwiftUI

// MARK: - L2 Opaque Code / Output Container

/// Opaque L2 container for code snippets, CLI output, and unified diffs.
///
/// Always renders on `RackSurface.codeFill` (`NSColor.textBackgroundColor`) with contrast-aware
/// borders and `.textSelection(.enabled)` — never applies Liquid Glass.
struct RackCodeContainer<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var containerWidth: CGFloat = 0

    let minHeight: CGFloat?
    let maxHeight: CGFloat?
    let axes: Axis.Set
    @ViewBuilder let content: () -> Content

    init(
        minHeight: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        axes: Axis.Set = [.vertical, .horizontal],
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.axes = axes
        self.content = content
    }

    var body: some View {
        ScrollView(axes) {
            content()
                .frame(minWidth: containerWidth, maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: minHeight, maxHeight: maxHeight)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(containerWidth - newWidth) > 0.5 {
                containerWidth = newWidth
            }
        }
        .background(RackSurface.codeFill, in: RackRadius.controlShape)
        .clipShape(RackRadius.controlShape)
        .overlay {
            RackRadius.controlShape.strokeBorder(
                RackSurface.codeBorder(contrast: colorSchemeContrast),
                lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
            )
        }
        .textSelection(.enabled)
    }
}

struct RackMonospacedCodeText: View {
    let text: String
    let emptyPlaceholder: String?

    var body: some View {
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isBlank, let emptyPlaceholder {
            Text(emptyPlaceholder)
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .padding(RackSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(text)
                .font(RackTypography.code)
                .foregroundStyle(.primary)
                .padding(RackSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension RackCodeContainer where Content == RackMonospacedCodeText {
    init(
        text: String,
        emptyPlaceholder: String? = nil,
        minHeight: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        axes: Axis.Set = [.vertical, .horizontal]
    ) {
        self.init(minHeight: minHeight, maxHeight: maxHeight, axes: axes) {
            RackMonospacedCodeText(text: text, emptyPlaceholder: emptyPlaceholder)
        }
    }
}

// MARK: - Stable-ID Unified Diff Model & View

/// Immutable parsed line in a unified diff snapshot with a cheap, stable, unique 1-based line ID.
struct RackDiffLine: Identifiable, Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case addition
        case deletion
        case hunkHeader
        case context
    }

    let id: Int
    let text: String
    let kind: Kind

    static func parse(_ diffText: String) -> [RackDiffLine] {
        guard !diffText.isEmpty else { return [] }
        let rawLines = diffText.split(separator: "\n", omittingEmptySubsequences: false)
        var parsed: [RackDiffLine] = []
        parsed.reserveCapacity(rawLines.count)

        var inHunk = false
        var remainingOld: Int?
        var remainingNew: Int?

        for (index, slice) in rawLines.enumerated() {
            let line = String(slice)
            let kind: Kind

            if line.hasPrefix("@@") {
                inHunk = true
                let counts = parseHunkLineCounts(from: line)
                remainingOld = counts?.old
                remainingNew = counts?.new
                kind = .hunkHeader
            } else if !inHunk {
                kind = .context
            } else if line.hasPrefix("diff --git ") {
                inHunk = false
                remainingOld = nil
                remainingNew = nil
                kind = .context
            } else if line.hasPrefix("+") {
                kind = .addition
                if let current = remainingNew {
                    remainingNew = max(0, current - 1)
                }
            } else if line.hasPrefix("-") {
                kind = .deletion
                if let current = remainingOld {
                    remainingOld = max(0, current - 1)
                }
            } else if line.hasPrefix("\\ ") {
                kind = .context
            } else {
                kind = .context
                if let currentOld = remainingOld {
                    remainingOld = max(0, currentOld - 1)
                }
                if let currentNew = remainingNew {
                    remainingNew = max(0, currentNew - 1)
                }
            }

            if let old = remainingOld, let new = remainingNew, old == 0, new == 0 {
                inHunk = false
                remainingOld = nil
                remainingNew = nil
            }

            parsed.append(RackDiffLine(id: index + 1, text: line, kind: kind))
        }
        return parsed
    }

    private static func parseHunkLineCounts(from headerLine: String) -> (old: Int, new: Int)? {
        guard headerLine.hasPrefix("@@ "),
            let closingRange = headerLine.range(
                of: " @@", range: headerLine.index(headerLine.startIndex, offsetBy: 3)..<headerLine.endIndex)
        else {
            return nil
        }
        let body = headerLine[headerLine.index(headerLine.startIndex, offsetBy: 3)..<closingRange.lowerBound]
        let tokens = body.split(separator: " ")
        guard tokens.count >= 2,
            let oldCount = parseSpanCount(tokens[0], expectedPrefix: "-"),
            let newCount = parseSpanCount(tokens[1], expectedPrefix: "+")
        else {
            return nil
        }
        return (oldCount, newCount)
    }

    private static func parseSpanCount(_ token: Substring, expectedPrefix: Character) -> Int? {
        guard token.first == expectedPrefix else { return nil }
        let payload = token.dropFirst()
        if let commaIndex = payload.firstIndex(of: ",") {
            let startText = payload[..<commaIndex]
            let countText = payload[payload.index(after: commaIndex)...]
            guard Int(startText) != nil, let count = Int(countText), count >= 0 else {
                return nil
            }
            return count
        }
        guard Int(payload) != nil else { return nil }
        return 1
    }
}

/// Renders a unified diff using stable `RackDiffLine` identifiers (zero `id: \.offset`)
/// and CmdRack's 5-tone semantic palette.
struct RackUnifiedDiffView: View {
    private let precomputedLines: [RackDiffLine]?
    private let rawDiffText: String?
    @State private var cachedLines: [RackDiffLine]

    /// Preferred initializer when the caller (e.g. a Store) already parsed `RackDiffLine` values.
    init(lines: [RackDiffLine]) {
        self.precomputedLines = lines
        self.rawDiffText = nil
        self._cachedLines = State(initialValue: [])
    }

    /// Convenience initializer that parses `diffText` once on mount and only re-parses when `diffText` changes.
    init(diffText: String) {
        self.precomputedLines = nil
        self.rawDiffText = diffText
        self._cachedLines = State(initialValue: RackDiffLine.parse(diffText))
    }

    private var displayedLines: [RackDiffLine] {
        precomputedLines ?? cachedLines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(displayedLines) { line in
                RackDiffLineRow(line: line)
            }
        }
        .padding(.vertical, 6)
        .textSelection(.enabled)
        .onChange(of: rawDiffText) { _, newValue in
            if let newValue {
                cachedLines = RackDiffLine.parse(newValue)
            }
        }
    }
}

private struct RackDiffLineRow: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let line: RackDiffLine

    var body: some View {
        Text(line.text.isEmpty ? " " : line.text)
            .font(RackTypography.code)
            .foregroundStyle(foregroundColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, RackSpacing.sm)
            .padding(.vertical, 2)
            .background(backgroundColor)
    }

    private var foregroundColor: Color {
        switch line.kind {
        case .addition, .deletion, .context:
            .primary
        case .hunkHeader:
            .secondary
        }
    }

    private var backgroundColor: Color {
        switch line.kind {
        case .addition:
            RackSemanticTone.success.backgroundTint(contrast: colorSchemeContrast)
        case .deletion:
            RackSemanticTone.destructive.backgroundTint(contrast: colorSchemeContrast)
        case .hunkHeader, .context:
            .clear
        }
    }
}

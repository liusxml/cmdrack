import AppKit

/// Shared clipboard helper for copying commands, snippets, and paths on macOS.
@MainActor
enum RackPasteboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Sends ⌘V to the frontmost app so a clicked clip lands right at the cursor.
///
/// Requires Accessibility permission. Without it Clippy stays copy-only and
/// shows a quiet "Enable Paste" pill in the bar — the system permission dialog
/// is only ever raised when the user explicitly asks for it, never as a side
/// effect of copying or pasting.
@MainActor
enum Paster {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Self-tests must never type into whatever app happens to be frontmost.
    static var isDisabled = false

    private static var lastPasteAt = Date.distantPast

    /// Returns true if the paste keystroke was posted.
    @discardableResult
    static func pasteToFrontmostApp() -> Bool {
        guard !isDisabled, isTrusted else { return false }
        // One ⌘V per interaction, no matter how many callers race here.
        guard Date().timeIntervalSince(lastPasteAt) > 0.3 else { return false }
        lastPasteAt = Date()
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
        return true
    }

    /// User-initiated: registers Clippy in the Accessibility list (so there is
    /// a switch to flip) and opens that pane of System Settings.
    static func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

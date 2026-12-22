import AppKit
import ApplicationServices
import Foundation

/// Pastes dictated text into the currently focused app via the clipboard + synthetic `Cmd+V`,
/// restoring the user's prior clipboard text shortly afterward.
enum TextInjector {
    private static let virtualKeyV: CGKeyCode = 9

    @MainActor
    @discardableResult
    static func inject(text: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let payload = trimmed + " "
        let pasteboard = NSPasteboard.general
        let previousText = pasteboard.string(forType: .string)

        pasteboard.clearContents()
        guard pasteboard.setString(payload, forType: .string) else { return false }
        let injectedChangeCount = pasteboard.changeCount

        guard let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyV, keyDown: false) else {
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)

        if let previousText {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                if pasteboard.changeCount == injectedChangeCount {
                    pasteboard.clearContents()
                    pasteboard.setString(previousText, forType: .string)
                }
            }
        }
        return true
    }
}

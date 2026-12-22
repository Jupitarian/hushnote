import AppKit
import ApplicationServices
import Observation

/// Global & local Right Option (`⌥`, keyCode 61) listener implementing Smart Push-to-Talk / Tap-to-Toggle:
/// - Hold Right ⌥ (≥ 0.38 s) to dictate, release to stop & paste.
/// - Quick tap Right ⌥ (< 0.38 s) to keep listening until the next Right ⌥ press.
/// - Pressing another key while holding Right ⌥ cancels dictation so normal `⌥+key` shortcuts keep working.
@MainActor @Observable
final class GlobalHotkeyService {
    static let rightOptionKeyCode: UInt16 = 61
    static let rightOptionDeviceMask: UInt = 0x0000_0040 // NX_DEVICERALTKEYMASK
    static let holdThresholdSeconds: TimeInterval = 0.38

    private(set) var isAccessibilityTrusted = AXIsProcessTrusted()

    var isSessionActive: (() -> Bool)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    @ObservationIgnored private var globalMonitor: Any?
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var rightOptionIsDown = false
    @ObservationIgnored private var rightOptionDownTime: TimeInterval = 0
    @ObservationIgnored private var chordUsed = false
    @ObservationIgnored private var stoppedOnThisPress = false
    @ObservationIgnored private var sessionStartedByHotkey = false

    func start() {
        refreshTrust()
        guard globalMonitor == nil, localMonitor == nil else { return }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            let type = event.type
            let keyCode = event.keyCode
            let flags = event.modifierFlags.rawValue
            Task { @MainActor in
                self?.handleEvent(type: type, keyCode: keyCode, modifierFlagsRaw: flags)
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            let type = event.type
            let keyCode = event.keyCode
            let flags = event.modifierFlags.rawValue
            MainActor.assumeIsolated {
                self?.handleEvent(type: type, keyCode: keyCode, modifierFlagsRaw: flags)
            }
            return event
        }
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        rightOptionIsDown = false
        chordUsed = false
        stoppedOnThisPress = false
        sessionStartedByHotkey = false
    }

    func refreshTrust() {
        isAccessibilityTrusted = AXIsProcessTrusted()
    }

    func requestAccessibilityPermission() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue!] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        isAccessibilityTrusted = trusted
        if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func handleEvent(type: NSEvent.EventType, keyCode: UInt16, modifierFlagsRaw: UInt) {
        if type == .keyDown {
            // Any normal key pressed while holding Right Option means it's a shortcut (e.g. Option+C), not dictation.
            if rightOptionIsDown && keyCode != Self.rightOptionKeyCode && !chordUsed {
                chordUsed = true
                if sessionStartedByHotkey {
                    sessionStartedByHotkey = false
                    onCancel?()
                }
            }
            return
        }

        guard type == .flagsChanged, keyCode == Self.rightOptionKeyCode else { return }
        let optionFlagPresent = (modifierFlagsRaw & NSEvent.ModifierFlags.option.rawValue) != 0
        let rightMaskPresent = (modifierFlagsRaw & Self.rightOptionDeviceMask) != 0
        let isDown = optionFlagPresent && (rightMaskPresent || !rightOptionIsDown)

        if isDown && !rightOptionIsDown {
            rightOptionIsDown = true
            rightOptionDownTime = ProcessInfo.processInfo.systemUptime
            chordUsed = false

            if isSessionActive?() == true {
                stoppedOnThisPress = true
                sessionStartedByHotkey = false
                onStop?()
            } else {
                stoppedOnThisPress = false
                sessionStartedByHotkey = true
                onStart?()
            }
        } else if !isDown && rightOptionIsDown {
            rightOptionIsDown = false
            if stoppedOnThisPress {
                stoppedOnThisPress = false
                return
            }
            if chordUsed {
                chordUsed = false
                return
            }
            let held = ProcessInfo.processInfo.systemUptime - rightOptionDownTime
            if held >= Self.holdThresholdSeconds {
                sessionStartedByHotkey = false
                onStop?()
            }
            // Otherwise (< 0.38 s quick tap): stay listening until the next Right Option press.
        }
    }
}

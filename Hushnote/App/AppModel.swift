import AppKit
import Observation

@MainActor @Observable
final class AppModel {
    enum InputMode: String, CaseIterable, Identifiable {
        case whisper = "Whisper"
        case silentLips = "Silent Lips"
        var id: String { rawValue }
    }

    let audio = AudioService()
    let transcriber = MicTranscriber()
    let camera = CameraLipService()
    let lipEngine = LipReadingEngine()
    let hotkey = GlobalHotkeyService()
    let floatingHUD = FloatingHUDController()

    var mode: InputMode = .whisper {
        didSet {
            guard oldValue != mode else { return }
            handleModeChange(from: oldValue, to: mode)
        }
    }

    var autoPasteEnabled = true
    private(set) var lastDictatedText = ""
    private(set) var lipError: String?
    private(set) var copiedJustNow = false

    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var copyResetTask: Task<Void, Never>?
    @ObservationIgnored private var hudTimer: Timer?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var isToggling = false
    @ObservationIgnored private var startedFromBackground = false

    var isListening: Bool {
        audio.isRunning && transcriber.isRunning
    }

    var isActive: Bool {
        mode == .whisper ? isListening : camera.isRecording
    }

    var transcript: String {
        transcriber.fullText
    }

    var wordCount: Int {
        transcript.split { $0.isWhitespace || $0.isNewline }.count
    }

    var currentError: String? {
        switch mode {
        case .whisper:
            return audio.error ?? transcriber.error
        case .silentLips:
            if let camErr = camera.error { return camErr }
            if let lipError { return lipError }
            if case .unavailable(let msg) = lipEngine.state { return msg }
            return nil
        }
    }

    func start() {
        guard !started else { return }
        started = true
        audio.refreshDevices()
        transcriber.onCommittedSegment = { [weak self] segment in
            self?.handleCommittedSegment(segment)
        }
        transcriber.warmUp()
        installKeyMonitor()
        setupGlobalHotkey()

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hotkey.refreshTrust()
            }
        }
    }

    func shutdown() {
        hudTimer?.invalidate()
        hudTimer = nil
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        hotkey.stop()
        floatingHUD.hide()
        transcriber.shutdown()
        audio.stop()
        camera.stopCamera()
        lipEngine.stop()
    }

    func togglePrimaryAction() async {
        guard !isToggling else { return }
        isToggling = true
        defer { isToggling = false }

        switch mode {
        case .whisper:
            await toggleWhisper(fromGlobalHotkey: false)
        case .silentLips:
            await toggleLipReading()
        }
    }

    func toggleListening() async {
        await togglePrimaryAction()
    }

    func toggleDictationFromMenuBar() async {
        guard !isToggling else { return }
        isToggling = true
        defer { isToggling = false }
        if mode != .whisper {
            mode = .whisper
        }
        await toggleWhisper(fromGlobalHotkey: true)
    }

    func copyTranscript() {
        let value = transcript.isEmpty ? lastDictatedText : transcript
        guard !value.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)

        copiedJustNow = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.copiedJustNow = false
        }
    }

    func clearTranscript() {
        transcriber.clear()
        lipError = nil
        copiedJustNow = false
    }

    func retryLipSetup() {
        lipError = nil
        Task { await camera.startCamera() }
        lipEngine.startIfNeeded()
    }

    func openPrivacySettings() {
        if mode == .silentLips {
            openCameraPrivacySettings()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Global Right Option Hotkey

    private func setupGlobalHotkey() {
        hotkey.isSessionActive = { [weak self] in
            guard let self else { return false }
            return self.isListening || self.audio.isRunning
        }

        hotkey.onStart = { [weak self] in
            Task { @MainActor in
                guard let self, !self.isToggling else { return }
                self.isToggling = true
                defer { self.isToggling = false }
                if self.mode != .whisper {
                    self.mode = .whisper
                }
                await self.startWhisper(fromGlobalHotkey: true)
            }
        }

        hotkey.onStop = { [weak self] in
            Task { @MainActor in
                guard let self, !self.isToggling else { return }
                self.isToggling = true
                defer { self.isToggling = false }
                await self.stopWhisper()
            }
        }

        hotkey.onCancel = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.cancelWhisper()
            }
        }

        hotkey.start()
    }

    private func handleCommittedSegment(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastDictatedText = trimmed

        let shouldAutoPaste = autoPasteEnabled && (!NSApp.isActive || startedFromBackground)
        if shouldAutoPaste {
            let injected = TextInjector.inject(text: trimmed)
            if injected {
                floatingHUD.flashPasted(trimmed)
            } else if !hotkey.isAccessibilityTrusted {
                floatingHUD.flashError("Enable Accessibility to auto-paste")
            }
        }
    }

    private func startHUDUpdates() {
        hudTimer?.invalidate()
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening else { return }
                if self.startedFromBackground || !NSApp.isActive {
                    self.floatingHUD.update(partialText: self.transcriber.partialText, barLevels: self.audio.barLevels)
                }
            }
        }
    }

    private func stopHUDUpdates() {
        hudTimer?.invalidate()
        hudTimer = nil
    }

    // MARK: - Mode Switching & Capture

    private func handleModeChange(from oldMode: InputMode, to newMode: InputMode) {
        if oldMode == .whisper {
            stopHUDUpdates()
            audio.stop()
            Task { await transcriber.stopAndFlush() }
            floatingHUD.hide()
        } else {
            camera.stopCamera()
        }
        lipError = nil

        if newMode == .silentLips {
            lipEngine.startIfNeeded()
            Task { await camera.startCamera() }
        }
    }

    private func toggleWhisper(fromGlobalHotkey: Bool) async {
        if isListening || audio.isRunning {
            await stopWhisper()
        } else {
            await startWhisper(fromGlobalHotkey: fromGlobalHotkey)
        }
    }

    private func startWhisper(fromGlobalHotkey: Bool) async {
        startedFromBackground = fromGlobalHotkey && !NSApp.isActive
        await audio.start()
        guard audio.isRunning else {
            if startedFromBackground, let err = audio.error {
                floatingHUD.flashError(err)
            }
            return
        }
        if startedFromBackground {
            floatingHUD.showListening(partialText: "", barLevels: audio.barLevels)
        }
        await transcriber.start(sink: audio.sink)
        if !transcriber.isRunning {
            audio.stop()
            if startedFromBackground, let err = transcriber.error {
                floatingHUD.flashError(err)
            } else {
                floatingHUD.hide()
            }
            return
        }
        startHUDUpdates()
    }

    private func stopWhisper() async {
        stopHUDUpdates()
        let wasBackground = startedFromBackground || !NSApp.isActive
        audio.stop()
        await transcriber.stopAndFlush()
        startedFromBackground = false
        if wasBackground {
            if case .pasted = floatingHUD.state.mode {
                // Let the brief green "Pasted" confirmation fade out on its own.
            } else if case .error = floatingHUD.state.mode {
                // Let the error pill remain visible briefly.
            } else {
                floatingHUD.hide()
            }
        }
    }

    private func cancelWhisper() {
        stopHUDUpdates()
        audio.stop()
        transcriber.cancelActiveCapture()
        startedFromBackground = false
        floatingHUD.hide()
    }

    private func toggleLipReading() async {
        if camera.isRecording {
            let clip = await camera.stopRecording()
            guard let url = clip.url else {
                lipError = "Could not save the video clip — try again."
                return
            }
            guard clip.duration >= 0.4 && clip.frameCount >= 8 else {
                try? FileManager.default.removeItem(at: url)
                lipError = "Move your lips a little longer before stopping."
                return
            }

            lipError = nil
            let result = await lipEngine.transcribe(videoURL: url)
            switch result {
            case .success(let text):
                transcriber.appendCommitted(text)
                lastDictatedText = text
            case .failure(let error):
                lipError = error.localizedDescription
            }
        } else {
            lipError = nil
            if !camera.isRunning {
                await camera.startCamera()
            }
            guard camera.isRunning else { return }
            if lipEngine.state == .idle || lipEngine.state == .unavailable("Lip-reading engine stopped unexpectedly. Switch modes to retry.") {
                lipEngine.startIfNeeded()
            }
            guard lipEngine.state == .ready else { return }
            camera.startRecording()
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 49, !event.isARepeat else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                if NSApp.keyWindow?.firstResponder is NSText { return false }
                Task { await self.togglePrimaryAction() }
                return true
            }
            return handled ? nil : event
        }
    }
}

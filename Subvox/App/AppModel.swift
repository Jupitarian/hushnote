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

    var mode: InputMode = .whisper {
        didSet {
            guard oldValue != mode else { return }
            handleModeChange(from: oldValue, to: mode)
        }
    }

    private(set) var lipError: String?
    private(set) var copiedJustNow = false

    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var copyResetTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var isToggling = false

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
        transcriber.warmUp()
        installKeyMonitor()
    }

    func shutdown() {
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
            await toggleWhisper()
        case .silentLips:
            await toggleLipReading()
        }
    }

    func toggleListening() async {
        await togglePrimaryAction()
    }

    func copyTranscript() {
        let value = transcript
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

    // MARK: - Mode Switching & Capture

    private func handleModeChange(from oldMode: InputMode, to newMode: InputMode) {
        if oldMode == .whisper {
            audio.stop()
            Task { await transcriber.stopAndFlush() }
        } else {
            camera.stopCamera()
        }
        lipError = nil

        if newMode == .silentLips {
            lipEngine.startIfNeeded()
            Task { await camera.startCamera() }
        }
    }

    private func toggleWhisper() async {
        if isListening || audio.isRunning {
            audio.stop()
            await transcriber.stopAndFlush()
        } else {
            await audio.start()
            guard audio.isRunning else { return }
            await transcriber.start(sink: audio.sink)
            if !transcriber.isRunning {
                audio.stop()
            }
        }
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

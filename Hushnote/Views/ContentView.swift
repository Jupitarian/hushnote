import CoreAudio
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var bindableModel = model
        VStack(spacing: 16) {
            header(mode: $bindableModel.mode)
            modeToolbar
            if model.mode == .silentLips {
                cameraPreviewCard
            }
            transcriptCard
            if let errorMessage = model.currentError {
                errorBanner(errorMessage)
            } else if model.mode == .whisper && model.autoPasteEnabled && !model.hotkey.isAccessibilityTrusted {
                accessibilityBanner
            }
            controlDock
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private func header(mode: Binding<AppModel.InputMode>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hushnote")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text(model.mode == .whisper ? "Whisper into your Mac" : "Move your lips — no sound needed")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Picker("Mode", selection: mode) {
                ForEach(AppModel.InputMode.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
        }
    }

    @ViewBuilder
    private var modeToolbar: some View {
        @Bindable var audio = model.audio
        if model.mode == .whisper {
            HStack(spacing: 10) {
                Toggle(isOn: $audio.whisperBoost) {
                    Label("Whisper Boost", systemImage: "ear.and.waveform")
                        .font(.callout.weight(.medium))
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .tint(audio.whisperBoost ? .accentColor : .secondary)
                .help("Boosts quiet whispers cleanly before transcription")

                if model.transcriber.engineState == .loading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(model.transcriber.engineLabel == "Parakeet TDT" ? "Loading Parakeet…" : "Loading Whisper…")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                }

                Spacer()

                Menu {
                    ForEach(audio.devices) { device in
                        Button {
                            audio.selectedDeviceID = device.id
                        } label: {
                            HStack {
                                Text(device.name)
                                if (audio.selectedDeviceID ?? AudioDevices.preferredBuiltInInputID()) == device.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    if !audio.devices.isEmpty {
                        Divider()
                    }
                    Button("Refresh Microphones") {
                        audio.refreshDevices()
                    }
                } label: {
                    Label(audio.selectedDeviceDisplayName, systemImage: "mic")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 190)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                lipEngineBadge
                Spacer()
                if case .unavailable = model.lipEngine.state {
                    Button("Retry") {
                        model.retryLipSetup()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var lipEngineBadge: some View {
        Group {
            switch model.lipEngine.state {
            case .idle, .loading:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Loading lip reader…")
                }
                .foregroundStyle(.secondary)
            case .ready:
                Label("Ready · On-device", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .transcribing:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Reading your lips…")
                }
                .foregroundStyle(Color.accentColor)
            case .unavailable:
                Label("Lip reader unavailable", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    // MARK: - Camera Preview Strip (Silent Lips Mode)

    private var cameraPreviewCard: some View {
        ZStack {
            if model.camera.permissionDenied {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Camera access is needed for Silent Lips")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button("Open Camera Settings") {
                        model.openCameraPrivacySettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .controlBackgroundColor))
            } else {
                CameraPreviewView(session: model.camera.session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !model.camera.isRunning {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Starting camera…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial)
                }

                // Subtle status pills
                VStack {
                    HStack {
                        if model.camera.isRunning {
                            Label(
                                model.camera.lipsDetected ? "Lips in view" : "Center your face",
                                systemImage: model.camera.lipsDetected ? "checkmark.circle.fill" : "viewfinder"
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                (model.camera.lipsDetected ? Color.green : Color.orange).opacity(0.85),
                                in: Capsule()
                            )
                        }

                        Spacer()

                        if model.camera.isRecording {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 7, height: 7)
                                Text(String(format: "%.1f s", model.camera.recordingDuration))
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.9), in: Capsule())
                        }
                    }
                    .padding(10)
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 190)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(model.camera.isRecording ? Color.red.opacity(0.75) : Color.primary.opacity(0.08), lineWidth: model.camera.isRecording ? 2 : 1)
        )
    }

    // MARK: - Main Transcript Card

    private var transcriptCard: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if model.transcript.isEmpty {
                            emptyState
                        } else {
                            transcriptText
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(20)
                                .id("transcript-bottom")
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 190)
                }
                .onChange(of: model.transcript) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("transcript-bottom", anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack(spacing: 12) {
                Text(model.wordCount == 1 ? "1 word" : "\(model.wordCount) words")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Label(
                    model.mode == .silentLips || model.transcriber.isOnDevice ? "Private · On-device" : "Speech Recognition",
                    systemImage: "lock.shield"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())

                Spacer()

                Button("Clear") {
                    model.clearTranscript()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.transcript.isEmpty)

                Button {
                    model.copyTranscript()
                } label: {
                    Label(model.copiedJustNow ? "Copied" : "Copy",
                          systemImage: model.copiedJustNow ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(model.copiedJustNow ? .green : .accentColor)
                .disabled(model.transcript.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, minHeight: 210, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(model.isActive ? Color.red.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var emptyState: some View {
        let icon: String = {
            if model.mode == .silentLips {
                return model.camera.isRecording ? "waveform" : "mouth"
            }
            return model.isListening ? "waveform" : "mic.badge.plus"
        }()

        let title: String = {
            if model.mode == .silentLips {
                if model.lipEngine.state == .transcribing { return "Reading your lips…" }
                if model.camera.isRecording { return "Move your lips now…" }
                return "Tap Start Lip Reading or press Space"
            }
            return model.isListening ? "Listening for your whisper…" : "Tap Start Whispering or press Space"
        }()

        return VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(model.isActive ? Color.red : Color.secondary)
                .symbolEffect(.variableColor.iterative, isActive: model.isActive)

            Text(title)
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)

            Text("Everything stays private on your Mac.")
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, minHeight: 190)
        .padding(24)
    }

    private var transcriptText: Text {
        let committed = model.transcriber.committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let partial = model.transcriber.partialText.trimmingCharacters(in: .whitespacesAndNewlines)

        let baseText = committed.isEmpty
            ? Text("")
            : Text(committed).foregroundColor(.primary)
        let spacerText = (!committed.isEmpty && !partial.isEmpty) ? Text(" ") : Text("")
        let liveText = partial.isEmpty
            ? Text("")
            : Text(partial).foregroundColor(.secondary)

        return (baseText + spacerText + liveText)
            .font(.system(size: 24, weight: .regular, design: .rounded))
    }

    // MARK: - Error Banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
            Spacer()
            if message.localizedCaseInsensitiveContains("System Settings") || message.localizedCaseInsensitiveContains("access is off") {
                Button("Open Privacy Settings") {
                    model.openPrivacySettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.circle.fill")
                .foregroundStyle(Color.accentColor)
            Text("Enable Accessibility once to hold Right ⌥ and auto-paste into any app.")
                .font(.callout)
                .foregroundStyle(.primary)
            Spacer()
            Button("Enable Auto-Paste") {
                model.hotkey.requestAccessibilityPermission()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Bottom Control Dock

    private var controlDock: some View {
        VStack(spacing: 10) {
            if model.mode == .whisper {
                WhisperBars(levels: model.audio.barLevels, isActive: model.isListening)
                    .frame(height: 28)

                Button {
                    Task { await model.togglePrimaryAction() }
                } label: {
                    Label(
                        model.isListening ? "Stop Listening" : "Start Whispering",
                        systemImage: model.isListening ? "stop.fill" : "mic.fill"
                    )
                    .font(.headline)
                    .frame(minWidth: 215, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(model.isListening ? .red : .accentColor)
            } else {
                if model.lipEngine.state == .transcribing {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Reading your lips…")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 215, minHeight: 48)
                } else {
                    let canStart = model.camera.isRunning && model.lipEngine.state == .ready
                    Button {
                        Task { await model.togglePrimaryAction() }
                    } label: {
                        Label(
                            model.camera.isRecording ? "Stop & Transcribe" : "Start Lip Reading",
                            systemImage: model.camera.isRecording ? "stop.fill" : "video.fill"
                        )
                        .font(.headline)
                        .frame(minWidth: 215, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(model.camera.isRecording ? .red : .accentColor)
                    .disabled(!model.camera.isRecording && !canStart)
                }
            }

            Text(model.mode == .whisper
                 ? "Hold or tap Right ⌥ anywhere · or press Space here"
                 : "Press Space to start or stop")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 2)
    }
}

private struct WhisperBars: View {
    var levels: [Float]
    var isActive: Bool

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<7, id: \.self) { index in
                let raw = index < levels.count ? CGFloat(levels[index]) : 0
                let normalized = isActive ? max(0.14, min(1.0, raw)) : 0.14
                Capsule()
                    .fill(isActive ? Color.red.opacity(0.85) : Color.secondary.opacity(0.25))
                    .frame(width: 6, height: 6 + normalized * 22)
                    .animation(.easeOut(duration: 0.09), value: normalized)
            }
        }
    }
}

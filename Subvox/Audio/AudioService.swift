import AVFoundation
import CoreAudio
import Observation

/// Fans microphone buffers out to consumers on the audio render thread.
final class AudioSink: @unchecked Sendable {
    typealias Consumer = (AVAudioPCMBuffer, AVAudioTime) -> Void

    private let lock = NSLock()
    private var consumers: [UUID: Consumer] = [:]
    private var onMetrics: ((WhisperProcessor.Metrics) -> Void)?
    private var processor = WhisperProcessor()
    private var whisperBoost = true

    func add(_ consumer: @escaping Consumer) -> UUID {
        let id = UUID()
        lock.withLock { consumers[id] = consumer }
        return id
    }

    func remove(_ id: UUID) {
        lock.withLock { _ = consumers.removeValue(forKey: id) }
    }

    func setWhisperBoost(_ enabled: Bool) {
        lock.withLock { whisperBoost = enabled }
    }

    func resetProcessor() {
        lock.withLock { processor.reset() }
    }

    func setMetricsHandler(_ handler: ((WhisperProcessor.Metrics) -> Void)?) {
        lock.withLock { onMetrics = handler }
    }

    func dispatch(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        let (current, metricsHandler, processed, metrics) = lock.withLock {
            let (buf, m) = processor.processCopy(buffer: buffer, boostEnabled: whisperBoost)
            return (Array(consumers.values), onMetrics, buf, m)
        }
        for consumer in current { consumer(processed, time) }
        metricsHandler?(metrics)
    }
}

@MainActor @Observable
final class AudioService {
    private(set) var isRunning = false
    private(set) var level: Float = 0
    private(set) var barLevels: [Float] = Array(repeating: 0, count: 7)
    private(set) var devices: [AudioDevices.Device] = []
    private(set) var activeDeviceName: String?
    private(set) var error: String?

    var whisperBoost = true {
        didSet { sink.setWhisperBoost(whisperBoost) }
    }

    /// `nil` means system default input; defaults to the built-in Mac microphone when available.
    var selectedDeviceID: AudioDeviceID? = AudioDevices.preferredBuiltInInputID() {
        didSet {
            guard oldValue != selectedDeviceID, isRunning else { return }
            stop()
            Task { await start() }
        }
    }

    var selectedDeviceDisplayName: String {
        if let id = selectedDeviceID, let dev = devices.first(where: { $0.id == id }) {
            return dev.name
        }
        if let activeDeviceName {
            return activeDeviceName
        }
        if let def = AudioDevices.defaultInputID().flatMap(AudioDevices.name(of:)) {
            return def
        }
        return "Mac Microphone"
    }

    @ObservationIgnored let sink = AudioSink()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var activeDeviceID: AudioDeviceID?
    @ObservationIgnored private var configObserver: NSObjectProtocol?

    init() {
        refreshDevices()
    }

    func refreshDevices() {
        devices = AudioDevices.inputDevices()
        if let id = selectedDeviceID, !devices.contains(where: { $0.id == id }) {
            selectedDeviceID = AudioDevices.preferredBuiltInInputID()
        }
    }

    func start() async {
        guard !isRunning else { return }
        error = nil
        refreshDevices()

        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            error = "Microphone access is off. Allow Subvox in System Settings › Privacy & Security › Microphone."
            return
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let targetID = selectedDeviceID ?? AudioDevices.preferredBuiltInInputID()
        if let targetID, let unit = input.audioUnit {
            var id = targetID
            let status = AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                error = "Could not connect to the selected microphone."
                return
            }
        }

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            error = "Selected microphone is unavailable."
            return
        }

        sink.resetProcessor()
        sink.setWhisperBoost(whisperBoost)
        sink.setMetricsHandler { [weak self] metrics in
            Task { @MainActor in
                self?.level = metrics.level
                self?.barLevels = metrics.barLevels
            }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tapBlock(for: sink))

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleConfigurationChange()
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            if let configObserver {
                NotificationCenter.default.removeObserver(configObserver)
                self.configObserver = nil
            }
            input.removeTap(onBus: 0)
            self.error = error.localizedDescription
            return
        }

        self.engine = engine
        self.activeDeviceID = targetID
        activeDeviceName = targetID.flatMap(AudioDevices.name(of:)) ?? "Mac Microphone"
        isRunning = true
    }

    func stop() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        self.activeDeviceID = nil
        sink.setMetricsHandler(nil)
        isRunning = false
        level = 0
        barLevels = Array(repeating: 0, count: 7)
        activeDeviceName = nil
    }

    private func handleConfigurationChange() {
        refreshDevices()
        guard let engine, isRunning else { return }
        let deviceMissing = activeDeviceID.map { id in !devices.contains(where: { $0.id == id }) } ?? true
        let format = engine.inputNode.outputFormat(forBus: 0)
        if deviceMissing || !engine.isRunning || format.sampleRate <= 0 || format.channelCount == 0 {
            stop()
            error = "Microphone disconnected."
        }
    }

    nonisolated private static func tapBlock(for sink: AudioSink) -> AVAudioNodeTapBlock {
        { buffer, time in sink.dispatch(buffer, time) }
    }
}

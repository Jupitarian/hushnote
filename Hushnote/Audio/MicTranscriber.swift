import AVFoundation
import Foundation
import Observation

/// Continuous on-device speech-to-text preferring **Parakeet TDT 0.6B v2** (`parakeet-mlx` on Apple Silicon GPU)
/// and falling back automatically to `faster-whisper` (`base.en` int8) if Parakeet is not installed.
@MainActor @Observable
final class MicTranscriber {
    enum EngineState: Equatable {
        case idle
        case loading
        case ready
        case unavailable(String)
    }

    struct WorkerError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private(set) var engineState: EngineState = .idle
    private(set) var engineLabel: String = "Parakeet TDT"
    private(set) var isRunning = false
    private(set) var committedText = ""
    private(set) var partialText = ""
    let isOnDevice = true
    private(set) var error: String?

    var onCommittedSegment: ((String) -> Void)?

    var fullText: String {
        let base = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return tail }
        if tail.isEmpty { return base }
        return "\(base) \(tail)"
    }

    @ObservationIgnored private var io: WhisperWorkerIO?
    @ObservationIgnored private let buffer = UtteranceBuffer()
    @ObservationIgnored private var sinkID: UUID?
    @ObservationIgnored private weak var sink: AudioSink?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var lastPartialTime: TimeInterval = 0
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var commitGeneration = 0

    func warmUp() {
        switch engineState {
        case .loading, .ready:
            return
        case .idle, .unavailable:
            break
        }

        guard let engineDir = LipReadingEngine.locateEngineDirectory() else {
            engineState = .unavailable("Speech engine was not found in LipEngine/.")
            return
        }

        let fm = FileManager.default
        let parakeetPython = engineDir.appendingPathComponent(".parakeet-venv/bin/python")
        let parakeetWorker = engineDir.appendingPathComponent("parakeet_worker.py")
        let whisperPython = engineDir.appendingPathComponent(".venv/bin/python")
        let whisperWorker = engineDir.appendingPathComponent("whisper_worker.py")

        let chosenPython: URL
        let chosenWorker: URL
        if fm.isExecutableFile(atPath: parakeetPython.path) && fm.fileExists(atPath: parakeetWorker.path) {
            chosenPython = parakeetPython
            chosenWorker = parakeetWorker
            engineLabel = "Parakeet TDT"
        } else if fm.isExecutableFile(atPath: whisperPython.path) && fm.fileExists(atPath: whisperWorker.path) {
            chosenPython = whisperPython
            chosenWorker = whisperWorker
            engineLabel = "Whisper base.en"
        } else {
            engineState = .unavailable("No speech worker found in LipEngine/. Run ./scripts/setup_engines.sh.")
            return
        }

        engineState = .loading
        let workerIO = WhisperWorkerIO(
            engineDir: engineDir,
            pythonURL: chosenPython,
            workerURL: chosenWorker,
            label: engineLabel
        )
        workerIO.onStatus = { [weak self] state in
            Task { @MainActor in
                guard let self, self.io === workerIO else { return }
                self.engineState = state
            }
        }
        io = workerIO
        workerIO.launch()
    }

    func shutdown() {
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        if let sinkID { sink?.remove(sinkID) }
        sinkID = nil
        buffer.clear()
        io?.shutdown()
        io = nil
        engineState = .idle
    }

    func start(sink: AudioSink) async {
        guard !isRunning else { return }
        error = nil

        warmUp()

        // Wait up to 15 s if the local model is still warming up.
        let deadline = Date().addingTimeInterval(15.0)
        while engineState == .loading && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(80))
        }

        guard engineState == .ready, io != nil else {
            if case .unavailable(let msg) = engineState {
                error = msg
            } else {
                error = "\(engineLabel) is still loading — please try again in a moment."
            }
            return
        }

        buffer.clear()
        partialText = ""
        lastPartialTime = 0
        inFlight = false
        self.sink = sink
        sinkID = sink.add { [buffer] pcm, _ in
            buffer.append(pcm)
        }
        isRunning = true

        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isRunning {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self.isRunning else { break }
                await self.pollBufferIfNeeded()
            }
        }
    }

    func stop() {
        Task { await stopAndFlush() }
    }

    func cancelActiveCapture() {
        guard isRunning else { return }
        commitGeneration += 1
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        if let sinkID { sink?.remove(sinkID) }
        sinkID = nil
        buffer.clear()
        partialText = ""
    }

    func stopAndFlush() async {
        guard isRunning else { return }
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        if let sinkID { sink?.remove(sinkID) }
        sinkID = nil

        // Wait briefly for any active partial request so the final commit doesn't collide.
        let waitDeadline = Date().addingTimeInterval(5.0)
        while inFlight && Date() < waitDeadline {
            try? await Task.sleep(for: .milliseconds(30))
        }

        let drained = buffer.drain()
        if drained.hasSpeech && drained.samples.count >= 4000 { // >= 0.25 s at 16 kHz
            if let text = await runTranscription(samples: drained.samples, partial: false), !text.isEmpty {
                appendCommitted(text)
                onCommittedSegment?(text)
            }
        } else {
            let trailing = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                appendCommitted(trailing)
                onCommittedSegment?(trailing)
            }
        }
        partialText = ""
    }

    func clear() {
        commitGeneration += 1
        committedText = ""
        partialText = ""
        buffer.clear()
        error = nil
    }

    func appendCommitted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let base = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        committedText = base.isEmpty ? trimmed : "\(base) \(trimmed)"
    }

    private func pollBufferIfNeeded() async {
        guard !inFlight else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let snap = buffer.snapshot()
        guard snap.hasSpeech, !snap.samples.isEmpty else { return }

        let silenceDuration = now - snap.lastSpeechTime
        let shouldCommit = silenceDuration >= 0.65 || snap.samples.count >= 160_000 // 10 s max chunk

        if shouldCommit {
            let drained = buffer.drain()
            guard drained.samples.count >= 4000 else { return }
            let gen = commitGeneration
            if let text = await runTranscription(samples: drained.samples, partial: false) {
                guard gen == commitGeneration else { return }
                if !text.isEmpty {
                    appendCommitted(text)
                    onCommittedSegment?(text)
                }
                partialText = ""
            }
            return
        }

        // Ultra-responsive live partial preview (~every 450 ms after >= 0.25 s buffered)
        if snap.samples.count >= 4000 && (now - lastPartialTime) >= 0.45 {
            lastPartialTime = now
            let gen = commitGeneration
            if let text = await runTranscription(samples: snap.samples, partial: true) {
                guard gen == commitGeneration, isRunning else { return }
                partialText = text
            }
        }
    }

    private func runTranscription(samples: [Float], partial: Bool) async -> String? {
        guard let workerIO = io, engineState == .ready else { return nil }
        inFlight = true
        defer { inFlight = false }

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hushnote-whisper-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        do {
            try Self.writeWav16kPCM16(samples: samples, to: wavURL)
        } catch {
            self.error = "Could not buffer audio for transcription."
            return nil
        }

        let result = await workerIO.sendTranscribe(audioPath: wavURL.path, partial: partial)
        switch result {
        case .success(let text):
            self.error = nil
            return text
        case .failure(let err):
            if !partial {
                self.error = err.localizedDescription
            }
            return nil
        }
    }

    // MARK: - Pure Audio Helpers (unit-tested in CLIRunner)

    /// Linearly resamples mono float audio from `fromRate` Hz down to 16,000 Hz.
    nonisolated static func resampleTo16k(_ samples: UnsafePointer<Float>, count: Int, fromRate: Double) -> [Float] {
        guard count > 0, fromRate > 0 else { return [] }
        let targetRate = 16_000.0
        if abs(fromRate - targetRate) < 1.0 {
            return Array(UnsafeBufferPointer(start: samples, count: count))
        }
        let ratio = fromRate / targetRate
        let outCount = max(1, Int(Double(count) / ratio))
        var output = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let s0 = samples[min(idx, count - 1)]
            let s1 = samples[min(idx + 1, count - 1)]
            output[i] = s0 + (s1 - s0) * frac
        }
        return output
    }

    /// Writes mono 16 kHz 16-bit little-endian PCM WAV data to disk.
    nonisolated static func writeWav16kPCM16(samples: [Float], to url: URL) throws {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)

        var data = Data(capacity: 44 + Int(dataSize))
        func appendASCII(_ str: String) { data.append(contentsOf: str.utf8) }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(UInt32(36) &+ dataSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        appendASCII("data")
        appendLE(dataSize)

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample.isFinite ? sample : 0))
            let pcm = Int16((clamped * 32767.0).rounded())
            appendLE(pcm)
        }

        try data.write(to: url, options: .atomic)
    }
}

/// Thread-safe 16 kHz utterance ring buffer with simple energy-based speech activity timestamps.
private final class UtteranceBuffer: @unchecked Sendable {
    struct Snapshot: Sendable {
        var samples: [Float]
        var hasSpeech: Bool
        var lastSpeechTime: TimeInterval
    }

    private let lock = NSLock()
    private var samples: [Float] = []
    private var hasSpeech = false
    private var lastSpeechTime: TimeInterval = 0
    private let maxSamples = 16_000 * 12 // Safety cap: 12 s

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        let resampled = MicTranscriber.resampleTo16k(channel, count: count, fromRate: buffer.format.sampleRate)
        guard !resampled.isEmpty else { return }

        var sumSq: Float = 0
        for s in resampled { sumSq += s * s }
        let rms = (sumSq / Float(resampled.count)).squareRoot()
        let now = ProcessInfo.processInfo.systemUptime

        lock.withLock {
            samples.append(contentsOf: resampled)
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }
            if rms > 0.008 {
                hasSpeech = true
                lastSpeechTime = now
            }
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(samples: samples, hasSpeech: hasSpeech, lastSpeechTime: lastSpeechTime)
        }
    }

    func drain() -> Snapshot {
        lock.withLock {
            let snap = Snapshot(samples: samples, hasSpeech: hasSpeech, lastSpeechTime: lastSpeechTime)
            samples.removeAll(keepingCapacity: true)
            hasSpeech = false
            lastSpeechTime = 0
            return snap
        }
    }

    func clear() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            hasSpeech = false
            lastSpeechTime = 0
        }
    }
}

/// Owns the persistent Python speech worker subprocess (`parakeet_worker.py` or `whisper_worker.py`).
private final class WhisperWorkerIO: @unchecked Sendable {
    var onStatus: ((MicTranscriber.EngineState) -> Void)?

    private let engineDir: URL
    private let pythonURL: URL
    private let workerURL: URL
    private let label: String
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var pendingContinuation: CheckedContinuation<Result<String, Error>, Never>?
    private var terminated = false

    init(engineDir: URL, pythonURL: URL, workerURL: URL, label: String) {
        self.engineDir = engineDir
        self.pythonURL = pythonURL
        self.workerURL = workerURL
        self.label = label
    }

    func launch() {
        let proc = Process()

        proc.executableURL = pythonURL
        proc.arguments = ["-u", workerURL.path]
        proc.currentDirectoryURL = engineDir

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeStdout(chunk)
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let (wasTerminated, continuation) = self.lock.withLock { () -> (Bool, CheckedContinuation<Result<String, Error>, Never>?) in
                let c = self.pendingContinuation
                self.pendingContinuation = nil
                return (self.terminated, c)
            }
            continuation?.resume(returning: .failure(MicTranscriber.WorkerError(message: "\(self.label) stopped unexpectedly.")))
            if !wasTerminated {
                self.onStatus?(.unavailable("\(self.label) stopped unexpectedly. Tap Start Whispering to retry."))
            }
        }

        do {
            try proc.run()
            lock.withLock {
                self.process = proc
                self.stdinHandle = inPipe.fileHandleForWriting
            }
        } catch {
            onStatus?(.unavailable("Could not start \(label): \(error.localizedDescription)"))
        }
    }

    func sendTranscribe(audioPath: String, partial: Bool) async -> Result<String, Error> {
        let payload: [String: Any] = ["audio": audioPath, "partial": partial]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let handle = lock.withLock({ stdinHandle }) else {
            return .failure(MicTranscriber.WorkerError(message: "Whisper engine is unavailable."))
        }

        return await withCheckedContinuation { continuation in
            lock.withLock {
                self.pendingContinuation = continuation
            }
            var line = data
            line.append(0x0A)
            do {
                try handle.write(contentsOf: line)
            } catch {
                let c = lock.withLock { () -> CheckedContinuation<Result<String, Error>, Never>? in
                    let p = self.pendingContinuation
                    self.pendingContinuation = nil
                    return p
                }
                c?.resume(returning: .failure(MicTranscriber.WorkerError(message: "Could not send audio to Whisper engine.")))
            }
        }
    }

    func shutdown() {
        let (proc, handle, pending) = lock.withLock { () -> (Process?, FileHandle?, CheckedContinuation<Result<String, Error>, Never>?) in
            terminated = true
            let p = process
            let h = stdinHandle
            let c = pendingContinuation
            process = nil
            stdinHandle = nil
            pendingContinuation = nil
            return (p, h, c)
        }
        pending?.resume(returning: .failure(MicTranscriber.WorkerError(message: "Cancelled.")))
        if let handle {
            try? handle.write(contentsOf: Data("{\"cmd\":\"quit\"}\n".utf8))
            try? handle.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private func consumeStdout(_ chunk: Data) {
        let lines: [Data] = lock.withLock {
            stdoutBuffer.append(chunk)
            var out: [Data] = []
            while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
                let line = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
                if !line.isEmpty { out.append(line) }
            }
            return out
        }
        for line in lines {
            handleLine(line)
        }
    }

    private func handleLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if let status = obj["status"] as? String {
            switch status {
            case "loading":
                onStatus?(.loading)
            case "ready":
                onStatus?(.ready)
            case "error":
                let message = (obj["error"] as? String) ?? "Could not load Whisper model."
                onStatus?(.unavailable(message))
            default:
                break
            }
            return
        }

        let continuation = lock.withLock { () -> CheckedContinuation<Result<String, Error>, Never>? in
            let c = pendingContinuation
            pendingContinuation = nil
            return c
        }
        guard let continuation else { return }

        if let err = obj["error"] as? String {
            continuation.resume(returning: .failure(MicTranscriber.WorkerError(message: err)))
        } else if let text = obj["text"] as? String {
            continuation.resume(returning: .success(text))
        } else {
            continuation.resume(returning: .failure(MicTranscriber.WorkerError(message: "Unexpected Whisper response.")))
        }
    }
}

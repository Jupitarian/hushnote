import Foundation
import Observation

/// Bridges Hushnote to the local on-device Auto-AVSR lip-reading worker (`LipEngine/lip_worker.py`).
@MainActor @Observable
final class LipReadingEngine {
    enum State: Equatable {
        case idle
        case loading
        case ready
        case transcribing
        case unavailable(String)

        var isBusy: Bool {
            self == .loading || self == .transcribing
        }
    }

    struct EngineError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private(set) var state: State = .idle

    @ObservationIgnored private var io: WorkerIO?

    /// Locates the bundled or workspace `LipEngine/` directory containing `.venv/bin/python` and `lip_worker.py`.
    nonisolated static func locateEngineDirectory() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let envPath = ProcessInfo.processInfo.environment["HUSHNOTE_LIP_ENGINE_DIR"], !envPath.isEmpty {
            candidates.append(URL(fileURLWithPath: envPath, isDirectory: true))
        }

        // When running `build/Hushnote.app`, climb two levels (`build/` -> workspace root) to reach `LipEngine/`.
        let appParent = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LipEngine", isDirectory: true)
        candidates.append(appParent)

        // Fallback to current working directory.
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("LipEngine", isDirectory: true))

        for dir in candidates {
            let py = dir.appendingPathComponent(".venv/bin/python").path
            let worker = dir.appendingPathComponent("lip_worker.py").path
            if fm.isExecutableFile(atPath: py) && fm.fileExists(atPath: worker) {
                return dir
            }
        }
        return nil
    }

    /// Formats uppercase LRS3 output into natural sentence case, preserving standalone `I` contractions.
    nonisolated static func formatSentence(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "<eos>", with: "")
            .replacingOccurrences(of: "▁", with: " ")
            .split { $0.isWhitespace || $0.isNewline }
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return "" }

        var chars = Array(cleaned.lowercased())
        if let firstLetter = chars.firstIndex(where: { $0.isLetter }) {
            chars[firstLetter] = Character(chars[firstLetter].uppercased())
        }
        let sentence = String(chars)

        guard let regex = try? NSRegularExpression(pattern: #"\bi(?=(?:'(?:m|ve|ll|d))?\b)"#) else {
            return sentence
        }
        let range = NSRange(sentence.startIndex..., in: sentence)
        return regex.stringByReplacingMatches(in: sentence, options: [], range: range, withTemplate: "I")
    }

    func startIfNeeded() {
        switch state {
        case .loading, .ready, .transcribing:
            return
        case .idle, .unavailable:
            break
        }

        guard let engineDir = Self.locateEngineDirectory() else {
            state = .unavailable("Lip-reading engine was not found in LipEngine/.")
            return
        }

        state = .loading
        let workerIO = WorkerIO(engineDir: engineDir)
        workerIO.onStatus = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.io === workerIO else { return }
                self.state = newState
            }
        }
        io = workerIO
        workerIO.launch()
    }

    func transcribe(videoURL: URL) async -> Result<String, Error> {
        defer { try? FileManager.default.removeItem(at: videoURL) }

        if state == .idle {
            startIfNeeded()
        }
        guard let workerIO = io else {
            return .failure(EngineError(message: "Lip-reading engine is not running."))
        }
        guard state == .ready else {
            return .failure(EngineError(message: "Lip-reading model is still getting ready — try again in a moment."))
        }

        state = .transcribing
        let result = await workerIO.sendTranscribe(videoPath: videoURL.path)
        if state == .transcribing {
            state = workerIO.isProcessAlive ? .ready : .unavailable("Lip-reading engine stopped unexpectedly.")
        }
        return result
    }

    func stop() {
        io?.shutdown()
        io = nil
        state = .idle
    }
}

/// Owns the persistent Python subprocess and line-buffered stdio pipes off the main thread.
private final class WorkerIO: @unchecked Sendable {
    var onStatus: ((LipReadingEngine.State) -> Void)?

    private let engineDir: URL
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var pendingContinuation: CheckedContinuation<Result<String, Error>, Never>?
    private var terminated = false

    init(engineDir: URL) {
        self.engineDir = engineDir
    }

    var isProcessAlive: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    func launch() {
        let proc = Process()
        let pythonURL = engineDir.appendingPathComponent(".venv/bin/python")
        let workerURL = engineDir.appendingPathComponent("lip_worker.py")

        proc.executableURL = pythonURL
        proc.arguments = ["-u", workerURL.path]
        proc.currentDirectoryURL = engineDir

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Drain stderr so noisy library logs never fill the pipe buffer.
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
            if let continuation {
                continuation.resume(returning: .failure(LipReadingEngine.EngineError(message: "Lip-reading engine stopped unexpectedly.")))
            }
            if !wasTerminated {
                self.onStatus?(.unavailable("Lip-reading engine stopped unexpectedly. Switch modes to retry."))
            }
        }

        do {
            try proc.run()
            lock.withLock {
                self.process = proc
                self.stdinHandle = inPipe.fileHandleForWriting
            }
        } catch {
            onStatus?(.unavailable("Could not start lip-reading engine: \(error.localizedDescription)"))
        }
    }

    func sendTranscribe(videoPath: String) async -> Result<String, Error> {
        let payload = ["video": videoPath]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let handle = lock.withLock({ stdinHandle }) else {
            return .failure(LipReadingEngine.EngineError(message: "Lip-reading engine is unavailable."))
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
                    let pending = self.pendingContinuation
                    self.pendingContinuation = nil
                    return pending
                }
                c?.resume(returning: .failure(LipReadingEngine.EngineError(message: "Could not send video clip to lip reader.")))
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
        pending?.resume(returning: .failure(LipReadingEngine.EngineError(message: "Cancelled.")))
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
            var extracted: [Data] = []
            while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
                let line = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
                if !line.isEmpty {
                    extracted.append(line)
                }
            }
            return extracted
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
                let message = (obj["error"] as? String) ?? "Could not load lip-reading model."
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
            continuation.resume(returning: .failure(LipReadingEngine.EngineError(message: err)))
        } else if let text = obj["text"] as? String {
            let formatted = LipReadingEngine.formatSentence(text)
            continuation.resume(returning: .success(formatted))
        } else {
            continuation.resume(returning: .failure(LipReadingEngine.EngineError(message: "Unexpected response from lip reader.")))
        }
    }
}

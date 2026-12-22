import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import SwiftUI
import Vision

/// Manages the Mac's front camera for Silent Lips mode:
/// - Streams live mirrored preview via `AVCaptureSession`
/// - Checks at ~6–7 Hz with Apple Vision whether your face and lips are in view
/// - Records lightweight video-only H.264 `.mp4` clips at ~25 fps for on-device lip reading
@MainActor @Observable
final class CameraLipService {
    let session = AVCaptureSession()

    private(set) var isRunning = false
    private(set) var isRecording = false
    private(set) var faceDetected = false
    private(set) var lipsDetected = false
    private(set) var permissionDenied = false
    private(set) var error: String?
    private(set) var recordingDuration: TimeInterval = 0
    private(set) var recordedFrameCount = 0

    @ObservationIgnored private let coordinator = VideoCaptureCoordinator()
    @ObservationIgnored private var isConfigured = false
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var recordingTimer: Timer?
    @ObservationIgnored private var recordingStartedAt: Date?

    func startCamera() async {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        error = nil
        permissionDenied = false

        let granted = await AVCaptureDevice.requestAccess(for: .video)
        guard granted else {
            permissionDenied = true
            error = "Camera access is off. Allow Hushnote in System Settings › Privacy & Security › Camera."
            return
        }

        if !isConfigured {
            do {
                try configureSession()
                isConfigured = true
            } catch {
                self.error = error.localizedDescription
                return
            }
        }

        coordinator.onFaceState = { [weak self] face, lips in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.faceDetected = face
                self.lipsDetected = lips
            }
        }

        let captureSession = session
        await withCheckedContinuation { continuation in
            coordinator.sessionQueue.async {
                if !captureSession.isRunning {
                    captureSession.startRunning()
                }
                continuation.resume()
            }
        }
        isRunning = captureSession.isRunning
    }

    func stopCamera() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        isRecording = false
        recordingDuration = 0
        recordedFrameCount = 0
        faceDetected = false
        lipsDetected = false

        coordinator.cancelRecording()
        guard isRunning else { return }
        isRunning = false

        let captureSession = session
        coordinator.sessionQueue.async {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    func startRecording() {
        guard isRunning, !isRecording else { return }
        error = nil
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hushnote-lip-\(UUID().uuidString).mp4")
        coordinator.beginRecording(outputURL: url)
        isRecording = true
        recordedFrameCount = 0
        recordingDuration = 0
        recordingStartedAt = Date()

        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, let start = self.recordingStartedAt else { return }
                self.recordingDuration = Date().timeIntervalSince(start)
                self.recordedFrameCount = self.coordinator.currentFrameCount()
            }
        }
    }

    func stopRecording() async -> (url: URL?, duration: TimeInterval, frameCount: Int) {
        recordingTimer?.invalidate()
        recordingTimer = nil
        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? recordingDuration
        recordingStartedAt = nil
        isRecording = false

        let result = await coordinator.finishRecording()
        recordedFrameCount = result.frameCount
        recordingDuration = duration
        return (result.url, duration, result.frameCount)
    }

    private func configureSession() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video)
        guard let camera else {
            throw NSError(
                domain: "HushnoteCamera",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No Mac camera was found."]
            )
        }

        // Aim for 25 fps to match the lip-reading model natively.
        if (try? camera.lockForConfiguration()) != nil {
            let target = CMTime(value: 1, timescale: 25)
            let supports25 = camera.activeFormat.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= 25 && $0.maxFrameRate >= 25
            }
            if supports25 {
                camera.activeVideoMinFrameDuration = target
                camera.activeVideoMaxFrameDuration = target
            }
            camera.unlockForConfiguration()
        }

        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else {
            throw NSError(
                domain: "HushnoteCamera",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not connect to your Mac camera."]
            )
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(coordinator, queue: coordinator.videoQueue)

        guard session.canAddOutput(output) else {
            throw NSError(
                domain: "HushnoteCamera",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Could not read video frames from your Mac camera."]
            )
        }
        session.addOutput(output)

        if let connection = output.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                // Keep non-mirrored frames for the lip-reading model; only the UI preview is mirrored.
                connection.isVideoMirrored = false
            }
        }
    }
}

/// Mirrored live preview layer for the front Mac camera.
struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateNSView(_ nsView: PreviewContainerView, context: Context) {
        if nsView.previewLayer.session !== session {
            nsView.previewLayer.session = session
        }
        if let connection = nsView.previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    final class PreviewContainerView: NSView {
        let previewLayer = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = previewLayer
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            previewLayer.frame = bounds
            if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        }
    }
}

/// Serialized sample-buffer recorder and throttled Vision face/lip detector.
private final class VideoCaptureCoordinator: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let sessionQueue = DispatchQueue(label: "com.hushnote.camera.session")
    let videoQueue = DispatchQueue(label: "com.hushnote.camera.video")

    var onFaceState: ((Bool, Bool) -> Void)?

    private let stateLock = NSLock()
    private var frameCount = 0
    private var lastVisionTime: TimeInterval = 0

    // Accessed exclusively on `videoQueue`.
    private var isRecording = false
    private var recordingURL: URL?
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var writerStarted = false
    private var lastFramePTS: CMTime = .invalid

    func currentFrameCount() -> Int {
        stateLock.withLock { frameCount }
    }

    func beginRecording(outputURL: URL) {
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.cleanupWriterOnQueue(deleteFile: true)
            self.recordingURL = outputURL
            self.isRecording = true
            self.writerStarted = false
            self.lastFramePTS = .invalid
            self.stateLock.withLock { self.frameCount = 0 }
        }
    }

    func cancelRecording() {
        videoQueue.async { [weak self] in
            self?.isRecording = false
            self?.cleanupWriterOnQueue(deleteFile: true)
            self?.stateLock.withLock { self?.frameCount = 0 }
        }
    }

    func finishRecording() async -> (url: URL?, frameCount: Int) {
        await withCheckedContinuation { continuation in
            videoQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: (nil, 0))
                    return
                }
                self.isRecording = false
                let count = self.stateLock.withLock { self.frameCount }
                guard let writer = self.writer,
                      let input = self.writerInput,
                      let url = self.recordingURL,
                      self.writerStarted,
                      count > 0 else {
                    self.cleanupWriterOnQueue(deleteFile: true)
                    continuation.resume(returning: (nil, count))
                    return
                }

                input.markAsFinished()
                let finishedURL = url
                self.writer = nil
                self.writerInput = nil
                self.recordingURL = nil
                self.writerStarted = false

                writer.finishWriting {
                    if writer.status == .completed {
                        continuation.resume(returning: (finishedURL, count))
                    } else {
                        try? FileManager.default.removeItem(at: finishedURL)
                        continuation.resume(returning: (nil, count))
                    }
                }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // 1. Throttled Vision check (~6–7 Hz) for "Lips in view" feedback.
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastVisionTime >= 0.15 {
            lastVisionTime = now
            detectFaceAndLips(in: pixelBuffer)
        }

        // 2. Append frame to H.264 clip when recording.
        guard isRecording, let url = recordingURL else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }
        if lastFramePTS.isValid && pts <= lastFramePTS { return }

        if writer == nil {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            do {
                try? FileManager.default.removeItem(at: url)
                let newWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: 1_500_000,
                        AVVideoExpectedSourceFrameRateKey: 25
                    ]
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                input.expectsMediaDataInRealTime = true
                if newWriter.canAdd(input) {
                    newWriter.add(input)
                    if newWriter.startWriting() {
                        newWriter.startSession(atSourceTime: pts)
                        writer = newWriter
                        writerInput = input
                        writerStarted = true
                    }
                }
            } catch {
                isRecording = false
                cleanupWriterOnQueue(deleteFile: true)
                return
            }
        }

        if let input = writerInput, input.isReadyForMoreMediaData, writer?.status == .writing {
            if input.append(sampleBuffer) {
                lastFramePTS = pts
                stateLock.withLock { frameCount += 1 }
            }
        }
    }

    private func detectFaceAndLips(in pixelBuffer: CVPixelBuffer) {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            let faces = request.results ?? []
            let hasFace = !faces.isEmpty
            let hasLips = faces.contains { face in
                face.landmarks?.outerLips != nil || face.landmarks?.innerLips != nil
            }
            onFaceState?(hasFace, hasLips)
        } catch {
            onFaceState?(false, false)
        }
    }

    private func cleanupWriterOnQueue(deleteFile: Bool) {
        if let writer, writer.status == .writing {
            writer.cancelWriting()
        }
        if deleteFile, let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        writer = nil
        writerInput = nil
        recordingURL = nil
        writerStarted = false
        lastFramePTS = .invalid
    }
}

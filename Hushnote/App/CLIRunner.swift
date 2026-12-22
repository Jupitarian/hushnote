import Foundation
import HushnoteObjC

/// Command-line diagnostic & verification runner (`Hushnote self-test`).
enum CLIRunner {
    static func handleArgumentsIfNeeded() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let first = args.first else { return false }
        switch first.lowercased() {
        case "self-test", "--self-test", "test", "--test":
            let ok = runSelfTests()
            exit(ok ? 0 : 1)
        case "help", "--help", "-h":
            printHelp()
            return true
        default:
            return false
        }
    }

    private static func printHelp() {
        print("""
        Hushnote — Private Mac Mic Whisper & Silent Lip Reading

        Usage:
          Hushnote              Launch native macOS GUI application
          Hushnote self-test    Run unit tests for Whisper DSP, AudioDevices, and LipReadingEngine
        """)
    }

    static func runSelfTests() -> Bool {
        print("=== Running Hushnote Self-Tests ===")
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: @autoclosure () -> Bool) {
            if condition() {
                print("  [PASS] \(name)")
                passed += 1
            } else {
                print("  [FAIL] \(name)")
                failed += 1
            }
        }

        let sampleRate = 16000.0
        let count = 1024

        // 1. High-pass filter strips DC offset
        var dcProc = WhisperProcessor()
        var dcSamples = [Float](repeating: 0.5, count: count * 4)
        var lastDcMetrics = WhisperProcessor.Metrics(level: 0, barLevels: [])
        dcSamples.withUnsafeMutableBufferPointer { buf in
            for block in 0..<4 {
                lastDcMetrics = dcProc.process(
                    samples: buf.baseAddress! + block * count,
                    count: count,
                    sampleRate: sampleRate,
                    boostEnabled: false
                )
            }
        }
        let tailMean = dcSamples.suffix(count).reduce(0, +) / Float(count)
        check("High-pass removes DC offset (tail mean < 0.02)", abs(tailMean) < 0.02)
        check("High-pass metrics finite", lastDcMetrics.level.isFinite && lastDcMetrics.barLevels.count == 7)

        // 2. Whisper boost amplifies quiet -40 dBFS (0.01 amplitude) 1 kHz tone
        var quietProc = WhisperProcessor()
        var quietBoosted = (0..<(count * 4)).map { i -> Float in
            0.01 * Float(sin(2.0 * Double.pi * 1000.0 * Double(i) / sampleRate))
        }
        var quietMetrics = WhisperProcessor.Metrics(level: 0, barLevels: [])
        quietBoosted.withUnsafeMutableBufferPointer { buf in
            for block in 0..<4 {
                quietMetrics = quietProc.process(
                    samples: buf.baseAddress! + block * count,
                    count: count,
                    sampleRate: sampleRate,
                    boostEnabled: true
                )
            }
        }
        let boostedPeak = quietBoosted.suffix(count).map { abs($0) }.max() ?? 0
        check("Whisper boost amplifies quiet -40 dBFS signal (> 0.025)", boostedPeak > 0.025)
        check("Visualizer 7 bars valid in [0, 1]", quietMetrics.barLevels.count == 7 && quietMetrics.barLevels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })

        // 3. Soft limiter keeps loud input strictly bounded within [-1, 1] and finite
        var loudProc = WhisperProcessor()
        var loudSamples = (0..<count).map { i -> Float in
            2.5 * Float(sin(2.0 * Double.pi * 600.0 * Double(i) / sampleRate))
        }
        var loudMetrics = WhisperProcessor.Metrics(level: 0, barLevels: [])
        loudSamples.withUnsafeMutableBufferPointer { buf in
            loudMetrics = loudProc.process(samples: buf.baseAddress!, count: count, sampleRate: sampleRate, boostEnabled: true)
        }
        let maxAbs = loudSamples.map { abs($0) }.max() ?? 999
        let allFinite = loudSamples.allSatisfy { $0.isFinite } && loudMetrics.level.isFinite
        check("Soft limiter bounds loud signal within [-1, 1]", maxAbs <= 1.0 && allFinite)

        // 4. AudioDevices enumeration runs cleanly
        let devices = AudioDevices.inputDevices()
        check("AudioDevices input enumeration returns array (count=\(devices.count))", devices.count >= 0)

        // 5. LipReadingEngine sentence formatting & engine directory discovery
        check("formatSentence handles uppercase & I contractions",
              LipReadingEngine.formatSentence("  I'M GOING   HOME AND I THINK I'LL SLEEP<eos> ") == "I'm going home and I think I'll sleep")
        check("formatSentence handles empty string",
              LipReadingEngine.formatSentence("   ") == "")
        let engineDir = LipReadingEngine.locateEngineDirectory()
        check("LipReadingEngine locates LipEngine/ (\(engineDir?.path ?? "nil"))", engineDir != nil)

        // 6. Local Whisper & Parakeet workers, resampling, and WAV writer checks
        let whisperExists = engineDir.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("whisper_worker.py").path)
        } ?? false
        check("LipEngine/whisper_worker.py exists", whisperExists)

        let parakeetWorkerExists = engineDir.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("parakeet_worker.py").path)
        } ?? false
        check("LipEngine/parakeet_worker.py exists", parakeetWorkerExists)

        let parakeetPyExists = engineDir.map {
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent(".parakeet-venv/bin/python").path)
        } ?? false
        check("LipEngine/.parakeet-venv/bin/python executable", parakeetPyExists)

        let sine48k = (0..<4800).map { Float(sin(2.0 * Double.pi * 440.0 * Double($0) / 48_000.0)) }
        let down16k = sine48k.withUnsafeBufferPointer {
            MicTranscriber.resampleTo16k($0.baseAddress!, count: $0.count, fromRate: 48_000.0)
        }
        check("resampleTo16k produces 1600 samples from 4800 @ 48 kHz", down16k.count == 1600)

        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("hushnote-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        var wavOk = false
        if (try? MicTranscriber.writeWav16kPCM16(samples: down16k, to: tmpWav)) != nil,
           let wavData = try? Data(contentsOf: tmpWav),
           wavData.count == 44 + down16k.count * 2,
           String(data: wavData.prefix(4), encoding: .ascii) == "RIFF" {
            wavOk = true
        }
        check("writeWav16kPCM16 writes valid RIFF/PCM16 header & payload", wavOk)

        // 7. Objective-C exception catcher bridges NSException into NSError
        var normalRan = false
        var normalError: NSError?
        let normalOk = HushnoteTryObjC({
            normalRan = true
        }, &normalError)
        check("HushnoteTryObjC succeeds on normal block", normalOk && normalRan && normalError == nil)

        var caughtError: NSError?
        let caughtOk = HushnoteTryObjC({
            NSException(name: .genericException, reason: "test-objc-exception", userInfo: nil).raise()
        }, &caughtError)
        let caughtDesc = caughtError?.localizedDescription ?? ""
        check("HushnoteTryObjC catches NSException into NSError", !caughtOk && caughtDesc.contains("test-objc-exception"))

        print("=== Summary: \(passed) passed, \(failed) failed ===")
        return failed == 0
    }
}

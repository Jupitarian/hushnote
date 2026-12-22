import AVFoundation
import Foundation

/// Pure real-time DSP for whispered speech:
/// 1. ~120 Hz first-order high-pass filter removes desk hum, AC, and breath plosive thumps.
/// 2. Adaptive RMS-aware Whisper Boost (up to ~4.5x / +13 dB on quiet whispers, easing off on normal speech).
/// 3. Smooth `tanh` soft limiter capped within [-0.95, 0.95] so boosted audio never clips.
/// 4. Smoothed overall loudness level and 7-bar spectrum-like visualizer levels.
struct WhisperProcessor: Sendable {
    struct Metrics: Sendable, Equatable {
        var level: Float
        var barLevels: [Float]
    }

    private var prevInput: Float = 0
    private var prevOutput: Float = 0
    private var currentGain: Float = 1.0
    private var smoothedLevel: Float = 0
    private var smoothedBars: [Float] = Array(repeating: 0, count: 7)

    mutating func reset() {
        prevInput = 0
        prevOutput = 0
        currentGain = 1.0
        smoothedLevel = 0
        smoothedBars = Array(repeating: 0, count: 7)
    }

    /// Processes mono float samples in-place, returning normalized level (`0...1`) and 7-bar levels.
    mutating func process(samples: UnsafeMutablePointer<Float>, count: Int, sampleRate: Double, boostEnabled: Bool) -> Metrics {
        guard count > 0, sampleRate > 0 else {
            return Metrics(level: smoothedLevel, barLevels: smoothedBars)
        }

        // First-order high-pass filter coefficient for ~120 Hz cutoff
        let dt = 1.0 / sampleRate
        let rc = 1.0 / (2.0 * Double.pi * 120.0)
        let alpha = Float(rc / (rc + dt))

        var sumSq: Float = 0
        var prevX = prevInput
        var prevY = prevOutput

        for i in 0..<count {
            let x = samples[i].isFinite ? samples[i] : 0
            let y = alpha * (prevY + x - prevX)
            prevX = x
            prevY = y
            samples[i] = y
            sumSq += y * y
        }
        prevInput = prevX
        prevOutput = prevY

        let rms = (sumSq / Float(count)).squareRoot()

        // Determine target adaptive gain
        let targetGain: Float
        if boostEnabled {
            if rms < 0.0004 {
                // Room noise floor: keep unity so hiss isn't amplified into fake speech
                targetGain = 1.0
            } else if rms < 0.04 {
                // Whisper zone: boost smoothly up to 14x (+23 dB), targeting ~0.14 RMS
                let desired = 0.14 / rms
                targetGain = min(14.0, max(1.0, desired))
            } else {
                // Normal speech: ease back toward unity
                targetGain = max(1.0, min(1.5, 0.14 / rms))
            }
        } else {
            targetGain = 1.0
        }

        // Smooth gain attack/release per buffer
        let gainSmooth: Float = targetGain < currentGain ? 0.35 : 0.15
        currentGain += (targetGain - currentGain) * gainSmooth

        var outSumSq: Float = 0
        let ceiling: Float = 0.95
        for i in 0..<count {
            let amplified = samples[i] * currentGain
            let limited = ceiling * Float(Foundation.tanh(Double(amplified / ceiling)))
            samples[i] = limited
            outSumSq += limited * limited
        }

        let outRms = (outSumSq / Float(count)).squareRoot()
        let db = 20.0 * Foundation.log10(max(outRms, 1e-6))
        let rawLevel = max(0, min(1, (db + 55.0) / 50.0))
        smoothedLevel = smoothedLevel * 0.45 + rawLevel * 0.55

        // Build 7 organic frequency-weighted bars from 7 slices across the buffer
        let barCount = 7
        let weights: [Float] = [0.65, 0.85, 1.0, 1.12, 1.0, 0.85, 0.65]
        let chunk = max(1, count / barCount)
        var newBars = [Float](repeating: 0, count: barCount)
        for b in 0..<barCount {
            let start = b * chunk
            let end = b == barCount - 1 ? count : min(count, start + chunk)
            var sliceSq: Float = 0
            var sliceDiffSq: Float = 0
            var lastVal: Float = start < count ? samples[start] : 0
            for j in start..<end {
                let s = samples[j]
                sliceSq += s * s
                let d = s - lastVal
                sliceDiffSq += d * d
                lastVal = s
            }
            let n = Float(max(1, end - start))
            let sRms = (sliceSq / n).squareRoot()
            let dRms = (sliceDiffSq / n).squareRoot()
            // Blend amplitude + crisp high-frequency whisper energy (higher bars emphasize consonant hiss)
            let hfBlend = Float(b) / Float(barCount - 1) * 0.55
            let combined = sRms * (1.0 - hfBlend * 0.3) + dRms * hfBlend
            let sDb = 20.0 * Foundation.log10(max(combined, 1e-6))
            let barVal = max(0.06, min(1.0, (sDb + 54.0) / 48.0 * weights[b]))
            let smoothed = smoothedBars[b] * 0.45 + barVal * 0.55
            smoothedBars[b] = smoothed
            newBars[b] = smoothed
        }

        return Metrics(level: smoothedLevel, barLevels: newBars)
    }

    /// Clones a mono/multi-channel `AVAudioPCMBuffer`, processes channel 0 in-place with `WhisperProcessor`,
    /// and returns `(processedBuffer, metrics)`.
    mutating func processCopy(buffer: AVAudioPCMBuffer, boostEnabled: Bool) -> (AVAudioPCMBuffer, Metrics) {
        let frameLength = buffer.frameLength
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: max(frameLength, 1)) else {
            return (buffer, Metrics(level: smoothedLevel, barLevels: smoothedBars))
        }
        copy.frameLength = frameLength
        let channelCount = Int(buffer.format.channelCount)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<channelCount {
                memcpy(dst[ch], src[ch], Int(frameLength) * MemoryLayout<Float>.size)
            }
            let metrics = process(
                samples: dst[0],
                count: Int(frameLength),
                sampleRate: buffer.format.sampleRate,
                boostEnabled: boostEnabled
            )
            // Keep secondary channels silent or mirrored if stereo so speech recognizer sees consistent mono energy
            if channelCount > 1 {
                for ch in 1..<channelCount {
                    memcpy(dst[ch], dst[0], Int(frameLength) * MemoryLayout<Float>.size)
                }
            }
            return (copy, metrics)
        }
        return (buffer, Metrics(level: smoothedLevel, barLevels: smoothedBars))
    }
}

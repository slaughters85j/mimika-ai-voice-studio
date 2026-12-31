//
//  MultiSpeakerRevoicer+BedMath.swift
//  mimika-ai-voice-studio
//
//  Pure sample math for the mix. Soft clip, loudness, silencing ranges, and adding speech back in, plus the small assignment row checks the mix uses.

import Foundation

extension MultiSpeakerRevoicer {

    // MARK: - Soft clip

    /// Piecewise soft-clip applied per-channel to the combined mix. Replaces the v1 brick-wall hard-clip — but does NOT color in-range samples (the failure mode of a global `tanh(x * 0.9)` curve).
    ///
    /// Curve:
    ///   * |x| ≤ knee (= 0.9)          → output = x (identity)
    ///   * |x| > knee                  → output = sign(x) * ( knee + (1 - knee) * tanh((|x| - knee) / (1 - knee)) )
    ///
    /// The identity branch guarantees ZERO coloration on typical-content samples. Above the knee, the tanh-shaped folding curve brings any overload smoothly toward ±1 instead of producing the audible "pop" of a brick-wall limiter.
    ///
    /// `nonisolated static` so tests can exercise the curve directly without spinning up the revoice pipeline.
    nonisolated static func softClip(_ samples: inout [Float]) {
        for i in 0..<samples.count {
            samples[i] = softClip(samples[i])
        }
    }

    /// Single-sample variant. Lets tests assert curve points (monotonicity, asymptote, in-range identity) without allocating arrays.
    nonisolated static func softClip(_ value: Float) -> Float {
        let knee: Float = 0.9
        let absX = abs(value)
        if absX <= knee {
            return value
        }
        let remaining: Float = 1.0 - knee
        let excess = absX - knee
        let compressed = remaining * tanh(excess / remaining)
        return value < 0 ? -(knee + compressed) : (knee + compressed)
    }

    // MARK: - RMS

    /// Mean-squared average of samples whose magnitude exceeds a silence threshold. Skipping near-zero samples gives a fair comparison between silence-padded isolated tracks and the TTS output (which has small non-zero values during pause regions due to fade ramps).
    nonisolated static func rmsOfActiveSamples(_ samples: [Float], silenceThreshold: Float = 0.001) -> Float {
        var sumSq: Double = 0
        var n: Int = 0
        for s in samples where abs(s) > silenceThreshold {
            sumSq += Double(s) * Double(s)
            n += 1
        }
        guard n > 0 else { return 0 }
        return Float(sqrt(sumSq / Double(n)))
    }

    // MARK: - Static helpers (bed manipulation)

    /// Pull L/R Float arrays out of an AudioBuffer. Mono inputs are upmixed (L = R = the mono samples) so the bed-modification loop can always work in a uniform stereo layout.
    nonisolated static func extractStereo(_ buffer: AudioBuffer) -> (left: [Float], right: [Float]) {
        switch buffer.channels {
        case let .mono(samples):
            return (samples, samples)
        case let .stereo(left, right):
            return (left, right)
        }
    }

    /// Zero out `ranges` (in seconds) on both `left` and `right` at `sampleRate`. Used by `.discard` and `.revoice` to silence the speaker's contribution to the bed before optionally adding TTS.
    ///
    /// `releaseTailSec` (default 0 = hard edges, the original behavior) ramps the bed back in linearly across the final stretch of each range instead of hard-zeroing it. The diarization end-pad extends every segment ~0.5 s past the detected speech end to recapture VAD-trimmed tails; hard-zeroing that pad mutes background music/SFX after every utterance in Audio-Preservation-off mode (where the bed is the raw mix). The ramp keeps the suppression where a speech tail may linger (early pad ≈ silent) while letting the background swell back in instead of dropping out.
    nonisolated static func zeroOutRanges(
        left: inout [Float],
        right: inout [Float],
        ranges: [ClosedRange<Double>],
        sampleRate: Int,
        releaseTailSec: Double = 0
    ) {
        for range in ranges {
            let startIdx = clampedSampleIndex(range.lowerBound, sampleRate: sampleRate, totalSamples: left.count)
            let endIdx = clampedSampleIndex(range.upperBound, sampleRate: sampleRate, totalSamples: left.count)
            if startIdx >= endIdx { continue }
            let releaseSamples = max(0, min(Int(releaseTailSec * Double(sampleRate)), endIdx - startIdx))
            let hardEnd = endIdx - releaseSamples
            for i in startIdx..<hardEnd {
                left[i] = 0
                right[i] = 0
            }
            if releaseSamples > 0 {
                for (k, i) in (hardEnd..<endIdx).enumerated() {
                    let g = Float(k + 1) / Float(releaseSamples + 1)
                    left[i] *= g
                    right[i] *= g
                }
            }
        }
    }

    /// Resample mono TTS (24 kHz) to `targetSampleRate` and ADD into `left` + `right` (duplicated). Used by `.revoice` to place synthesized speech back into the silenced segmentRanges of the vocals bed. No-op when ttsMono24k is empty.
    nonisolated static func addTTSOverlay(
        left: inout [Float],
        right: inout [Float],
        ttsMono24k: [Float],
        targetSampleRate: Int
    ) {
        guard !ttsMono24k.isEmpty else { return }
        let resampled: [Float]
        if targetSampleRate == ttsSampleRate {
            resampled = ttsMono24k
        } else {
            do {
                // Use DemucsResampler — it's the established AVAudioConverter-backed helper. Target length is computed to match the bed's sample count where the TTS would land.
                let targetLength = Int(
                    Double(ttsMono24k.count) * Double(targetSampleRate) / Double(ttsSampleRate)
                )
                resampled = try DemucsResampler.resampleMono(
                    ttsMono24k,
                    from: ttsSampleRate,
                    to: targetSampleRate,
                    targetLength: targetLength
                )
            } catch {
                FileHandle.standardError.write(Data(
                    "[Revoicer] TTS resample failed: \(error); using zero-length overlay\n".utf8
                ))
                return
            }
        }
        let n = min(resampled.count, left.count)
        for i in 0..<n {
            left[i] += resampled[i]
            right[i] += resampled[i]
        }
    }

    /// True if the assignment is the synthetic Background row.
    nonisolated static func isBackgroundRow(_ a: SpeakerAssignment) -> Bool {
        a.speakerID == SpeakerIsolatorConstants.backgroundSpeakerID
    }

    /// True if disposition is `.discard`.
    nonisolated static func isDiscarded(_ d: Disposition) -> Bool {
        if case .discard = d { return true }
        return false
    }

    /// Convert a time-in-seconds boundary to a sample index, clamped to `[0, totalSamples]`. Shared with `SpeakerIsolator`'s internal helper; restated here to avoid a cross-module dependency.
    nonisolated static func clampedSampleIndex(
        _ seconds: Double,
        sampleRate: Int,
        totalSamples: Int
    ) -> Int {
        let raw = Int((seconds * Double(sampleRate)).rounded())
        return max(0, min(totalSamples, raw))
    }
}

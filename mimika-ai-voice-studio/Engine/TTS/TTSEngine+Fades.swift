//
//  TTSEngine+Fades.swift
//  mimika-ai-voice-studio
//
//  Pure linear fades for pause boundaries and the end of speech tail.

import Foundation

extension TTSEngine {

    // MARK: - Boundary fade helpers (P0-4 / P0-5)
    //
    // Linear ramp over the first / last `fadeSamples` samples of a buffer. Port of the Python idiom:
    //   buffered_chunk[:n] *= torch.linspace(0.0, 1.0, n)  // fade-in
    //   buffered_chunk[-n:] *= torch.linspace(1.0, 0.0, n) // fade-out
    // The Python `linspace(a, b, n)` is INCLUSIVE on both ends — same here. With n == count (typical when fade covers a whole 1920- sample frame), the very first sample is multiplied by 0 and the very last by 1 on fade-in (and reversed on fade-out).

    nonisolated static func applyLinearFadeIn(_ samples: [Float], fadeSamples: Int) -> [Float] {
        let n = min(fadeSamples, samples.count)
        if n <= 0 { return samples }
        var out = samples
        if n == 1 {
            out[0] = 0
            return out
        }
        let denom = Float(n - 1)
        for i in 0..<n {
            out[i] *= Float(i) / denom
        }
        return out
    }

    /// Apply a linear fade ramp across a slice of a multi-frame tail region to the supplied frame's samples. Used by the AR loop to taper the EOS frame + post-EOS tail across multiple PCMFrame yields. The total ramp spans `totalTailFrames * samples.count` samples — gain is 1.0 at sample 0 of the EOS frame and 0.0 at the last sample of the final tail frame; everything between linearly interpolates.
    ///
    ///   * `framesIntoTail` — index of this frame within the tail region. 0 = the committed end of speech. A negative index is before the tail and changes nothing.
    ///   * `totalTailFrames` — total frame count in the tail region. `framesAfterEOS + 1` (EOS frame + N trailing).
    ///
    /// Returns input unchanged if `totalTailFrames <= 1` or the frame index is out of range.
    nonisolated static func applyTailFade(
        _ samples: [Float],
        framesIntoTail: Int,
        totalTailFrames: Int
    ) -> [Float] {
        guard totalTailFrames > 1, framesIntoTail >= 0, framesIntoTail < totalTailFrames else {
            return samples
        }
        let perFrame = samples.count
        let totalSamples = totalTailFrames * perFrame
        let baseGlobal = framesIntoTail * perFrame
        let denom = Float(totalSamples - 1)
        var out = samples
        for i in 0..<perFrame {
            let globalIdx = baseGlobal + i
            let gain = 1.0 - Float(globalIdx) / denom
            out[i] *= gain
        }
        return out
    }

    nonisolated static func applyLinearFadeOut(_ samples: [Float], fadeSamples: Int) -> [Float] {
        let n = min(fadeSamples, samples.count)
        if n <= 0 { return samples }
        var out = samples
        if n == 1 {
            out[out.count - 1] = 0
            return out
        }
        let denom = Float(n - 1)
        let start = out.count - n
        for i in 0..<n {
            // Ramp from 1.0 (at i = 0 of the ramp) down to 0.0 (at i = n - 1).
            out[start + i] *= Float(n - 1 - i) / denom
        }
        return out
    }
}

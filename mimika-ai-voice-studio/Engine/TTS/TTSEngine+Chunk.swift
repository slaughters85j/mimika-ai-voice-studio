//
//  TTSEngine+Chunk.swift
//  mimika-ai-voice-studio
//
//  Synthesizes one text chunk. The state capacity clamp, the prompt phase, the frame loop, and the noise it draws from.

import CoreML
import Foundation
import os

// MARK: - EndOfSpeechDetector

/// Decides when the voice is done from the CaLM model's per-step `eos_logit`.
///
/// The signal is noisy. A real end often lasts only one or two steps, and a missed one makes the voice say its last words again. In recorded signals from 504 chunks in 8 voices, no chunk had a run above the threshold before its real end, so a short run is safe to trust.
nonisolated struct EndOfSpeechDetector {
    /// Steps in a row above the threshold.
    private(set) var run = 0

    /// The step where speech ends, or nil to keep going. The end is placed `K.eosSettleFrames` after the first signal, so a short run and a long run stop at the same point.
    mutating func update(logit: Float, step: Int) -> Int? {
        run = logit > TTSEngine.K.eosLogitThreshold ? run + 1 : 0
        guard run >= TTSEngine.K.eosConsecutiveFrames || logit > TTSEngine.K.eosStrongLogit else { return nil }
        return max(step, step - run + 1 + TTSEngine.K.eosSettleFrames)
    }
}

extension TTSEngine {

    // MARK: - K/V frame budget (state-capacity clamp)

    /// Max AR steps a chunk may run so the CaLM K/V write position (`tPrompt + step`) stays inside the model's `K.maxSeq`-slot state. Writing past the last slot is undefined behavior: the ANE's e5rt runtime aborts the process (field crash signature:
    /// MLE5BindEmptyMemoryObjectToPort / SIGABRT on M4 + macOS 26.6), while GPU/CPU dispatch silently corrupts attention (garbled audio). Long voice prefixes (imported/recorded voices bake up to 200 positions vs 125–161 for stock) plus a long chunk can push `tPrompt + step` past `maxSeq` without this clamp.
    ///
    /// Pure + nonisolated for unit testing. Never negative: a `tPrompt` at/over capacity (corrupt voice metadata) yields 0 so the AR loop simply doesn't run rather than trapping on a negative Range.
    nonisolated static func kvFrameBudget(maxFrames: Int, tPrompt: Int) -> Int {
        max(0, min(maxFrames, K.maxSeq - tPrompt))
    }

    // MARK: - Chunk synthesis

    /// Synthesize one text chunk through the prompt-phase + AR loop. Yields PCM frames via the caller-supplied `yield` closure rather than directly to the AsyncStream continuation — `runTextSegment` wraps `yield` with a 1-frame buffer so it can apply boundary fades to the segment's first / last frame.
    func runSynthesisChunk(
        text: String,
        voice: LoadedVoice,
        options: SynthesisOptions,
        yield: (PCMFrame) -> Void,
        cancel: CancellationFlag,
        isLastChunk: Bool,
        rng: inout SeededGenerator
    ) throws {
        // Per-chunk text prep (P0-3): collapse whitespace, capitalize first, ensure terminal punctuation, pad short prompts. Also yields the per-chunk `framesAfterEosGuess` we add 2 to for trailing tail.
        guard let prepared = TextPreprocessor.prepareTextPrompt(text) else { return }
        var chunkOptions = options
        chunkOptions.framesAfterEOS = prepared.framesAfterEosGuess + 2

        if K.eosTraceEnabled {
            // Header for the trace block — text first 80 chars + the per-chunk tail-frame budget so we can correlate the step number where smoothedFire lands against the chunk length and shape.
            let textPreview = prepared.text.prefix(80)
            print("[EOS-TRACE] === chunk text: \"\(textPreview)\" framesAfterEOS=\(chunkOptions.framesAfterEOS) ===")
            print("[EOS-TRACE] step    logit  counter  fire")
        }

        // 1) Tokenize.
        let tTokenize = CFAbsoluteTimeGetCurrent()
        let (tokens, textLen) = try tokenizer.encode(prepared.text, paddedLength: K.tTextMax)
        guard textLen <= K.tTextMax else {
            throw TTSEngineError.textOverflow(actualTokens: textLen, max: K.tTextMax)
        }
        let tokenizeMs = (CFAbsoluteTimeGetCurrent() - tTokenize) * 1000
        print("[PocketTTS] tokenize: \(String(format: "%.1f", tokenizeMs))ms (\(textLen) tokens, framesAfterEOS=\(chunkOptions.framesAfterEOS))")

        // 2) Fresh states for each synthesize call (no carry-over from prior runs).
        let promptState = promptModel.makeState()
        let calmState = calmModel.makeState()
        let mimiState = mimiModel.makeState()

        // 3) Seed prompt_phase state with voice K/V (positions 0..tVoice).
        let tKV = CFAbsoluteTimeGetCurrent()
        try writeVoiceKV(into: promptState, voice: voice)
        let kvMs = (CFAbsoluteTimeGetCurrent() - tKV) * 1000

        // 4) Run prompt_phase once.
        let tPromptPhase = CFAbsoluteTimeGetCurrent()
        let tPrompt = try runPromptPhase(state: promptState, tokens: tokens, voiceOffset: voice.tVoice, textLength: textLen)
        let promptMs = (CFAbsoluteTimeGetCurrent() - tPromptPhase) * 1000
        print("[PocketTTS] prompt phase: \(String(format: "%.1f", promptMs))ms (KV write: \(String(format: "%.1f", kvMs))ms, t_prompt=\(tPrompt))")

        // 5) Copy populated KV from promptState into calmState.
        let tCopy = CFAbsoluteTimeGetCurrent()
        try copyKVState(from: promptState, to: calmState)
        let copyMs = (CFAbsoluteTimeGetCurrent() - tCopy) * 1000
        print("[PocketTTS] KV copy: \(String(format: "%.1f", copyMs))ms")

        // 6) Clamp the AR frame budget to the K/V state capacity — every
        // AR step writes at position `tPrompt + step` and the state has exactly `K.maxSeq` slots. See `kvFrameBudget` for why crossing the boundary is a hard crash on the ANE.
        let frameBudget = Self.kvFrameBudget(maxFrames: chunkOptions.maxFrames, tPrompt: tPrompt)
        if frameBudget < chunkOptions.maxFrames {
            print("[PocketTTS] frame budget clamped to \(frameBudget)/\(chunkOptions.maxFrames) (t_prompt=\(tPrompt), maxSeq=\(K.maxSeq))")
        }

        // 7) AR loop: CaLM → next_latent → Mimi → PCM frame → emit.
        var prevLatent = [Float](repeating: .nan, count: 1 * 1 * K.ldim)   // BOS = NaN
        var eosStep: Int? = nil
        // P-EOS-2: turns the model's noisy end signal into one decision.
        var endDetector = EndOfSpeechDetector()
        let loopStart = CFAbsoluteTimeGetCurrent()
        var produced = 0
        var firstStepMs = 0.0

        for step in 0..<frameBudget {
            if cancel.isCancelled {
                print("[PocketTTS] AR loop cancelled at frame \(step)/\(frameBudget)")
                break
            }
            let frameOffset = Int32(tPrompt + step)
            let noise = sampleTruncNormal(count: K.ldim, std: sqrt(chunkOptions.temperature), clamp: chunkOptions.noiseClamp, using: &rng)

            let (nextLatent, eosLogit) = try runCaLMStep(
                state: calmState,
                prevLatent: prevLatent,
                offset: frameOffset,
                noise: noise
            )
            if step == 0 { firstStepMs = (CFAbsoluteTimeGetCurrent() - loopStart) * 1000 }

            let detectedEnd = endDetector.update(logit: eosLogit, step: step)

            if K.eosTraceEnabled {
                let fireMark = (detectedEnd != nil && eosStep == nil) ? "FIRE" : (detectedEnd != nil ? "yes " : "no  ")
                print(String(
                    format: "[EOS-TRACE] %4d  %7.3f  %3d      %@",
                    step, eosLogit, endDetector.run, fireMark
                ))
            }

            let pcm = try runMimiStep(
                state: mimiState,
                latent: nextLatent,
                offset: Int32(step) * K.mimiOffsetPerFrame
            )

            produced = step + 1
            // `isFinal` is a stream-wide signal — only the absolute last frame of the whole synthesize call gets it. Per-chunk EOS tails are NOT final; the stream continues with the next chunk's prompt + AR loop. `StreamingPlayer` uses isFinal to schedule its drain callback (once per `play(stream:)`), so emitting it per-chunk would fire that callback multiple times — and SingleVoiceViewModel breaks its for-await on isFinal=true. Both wrong before the gate. See plan file. Record EOS BEFORE the yield so the EOS-detection frame itself is part of the tail-fade region (rather than emitting it at full amplitude and only fading the strictly post-EOS frames). `detectedEnd` is the step `EndOfSpeechDetector` commits to. Earlier above-threshold frames (steps 32, 33 in the canonical trace) keep playing at full amplitude; the fade starts at this committed-fire step so `framesAfterEOS` counts forward from a stable point.
            // The end can lie a step or two ahead, but never so far that the frame budget runs out before the final frame.
            if let end = detectedEnd, eosStep == nil { eosStep = max(step, min(end, frameBudget - (chunkOptions.framesAfterEOS + 1))) }

            // Budget-forced EOS: if the frame budget (state capacity or maxFrames) will end the loop before a natural EOS commits, commit one now so the chunk exits through the same tail-fade ramp as a real EOS — a fade at the boundary instead of a hard cut, and the stream-wide `isFinal` still lands on the chunk's last emitted frame.
            if eosStep == nil && step >= frameBudget - (chunkOptions.framesAfterEOS + 1) {
                eosStep = step
            }

            let isAtFinalChunkFrame = eosStep.map { step >= $0 + chunkOptions.framesAfterEOS } ?? false
            let final = isLastChunk && isAtFinalChunkFrame

            // P-EOS-1: tail-fade mitigation for the CaLM eos_logit perturbation under Core ML fp16 state. Per the conversion project's EOS-margin investigation (FP16_AR_DRIFT.md item
            // #4 follow-up), the Core ML model fires EOS ~3 frames
            // earlier than the fp32 reference and the perturbation isn't biased one direction — early-firing leaves cut-off articulation, late-firing leaves post-EOS noise. A linear 1.0 → 0.0 ramp across the entire tail region (EOS frame + framesAfterEOS trailing frames) smooths the cutoff in either direction without changing how many frames we emit (still matches upstream Python).
            let totalTailFrames = chunkOptions.framesAfterEOS + 1
            let pcmToYield: [Float]
            if let e = eosStep {
                pcmToYield = Self.applyTailFade(
                    pcm,
                    framesIntoTail: step - e,
                    totalTailFrames: totalTailFrames
                )
            } else {
                pcmToYield = pcm
            }
            yield(PCMFrame(samples: pcmToYield, isFinal: final))

            if let e = eosStep, step >= e + chunkOptions.framesAfterEOS { break }
            prevLatent = nextLatent
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - loopStart
        let audioSec = Double(produced * K.mimiPCMPerFrame) / 24_000.0
        let fps = elapsed > 0 ? Double(produced) / elapsed : 0
        let rtf = elapsed > 0 ? audioSec / elapsed : 0
        print("[PocketTTS] AR loop: \(produced) frames, \(String(format: "%.2f", audioSec))s audio in \(String(format: "%.2f", elapsed))s (\(String(format: "%.1f", fps)) fps, \(String(format: "%.1f", rtf))x real-time)")
        let timing = "prompt \(Int(promptMs)) ms, first step \(Int(firstStepMs)) ms, \(produced) frames at \(String(format: "%.1f", fps)) fps"
        if promptMs > K.slowPredictionMs || firstStepMs > K.slowPredictionMs {
            K.log.error("chunk: SLOW prediction — \(timing, privacy: .public)")
        } else {
            K.log.notice("chunk: \(timing, privacy: .public)")
        }
    }

    // MARK: - Noise generation

    /// Truncated normal sampler. Matches the reference FlowLM behavior (`torch.nn.init.trunc_normal_(mean=0, std=std, a=-clamp, b=clamp)`). Box-Muller for the underlying normal; rejection for the truncation. When `clamp` is nil, no truncation is applied (matches Python's `DEFAULT_NOISE_CLAMP = None`).
    ///
    /// Draws from the caller-supplied `SeededGenerator` (threaded from `runSynthesis`) so the whole utterance's noise is reproducible under a supplied seed. The generator is advanced in-place across frames.
    private func sampleTruncNormal(count: Int, std: Float, clamp: Float?, using generator: inout SeededGenerator) -> [Float] {
        var out = [Float](); out.reserveCapacity(count)
        while out.count < count {
            // Two independent uniforms in (0, 1] then Box-Muller for two normals
            let u1 = max(.leastNonzeroMagnitude, Float.random(in: 0..<1, using: &generator))
            let u2 = Float.random(in: 0..<1, using: &generator)
            let r = Float(sqrt(-2.0 * Double(log(u1))))
            let theta = 2 * Float.pi * u2
            let z0 = r * cos(theta)
            let z1 = r * sin(theta)
            for z in [z0, z1] {
                let x = z * std
                if let c = clamp {
                    if x >= -c && x <= c {
                        out.append(x)
                        if out.count == count { break }
                    }
                } else {
                    out.append(x)
                    if out.count == count { break }
                }
            }
        }
        return out
    }
}

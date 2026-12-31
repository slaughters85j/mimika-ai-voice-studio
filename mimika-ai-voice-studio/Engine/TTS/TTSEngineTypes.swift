//
//  TTSEngineTypes.swift
//  mimika-ai-voice-studio
//
//  The value types callers share with the engine. PCM frames, synthesis options, the slow start limit, and errors.

import CoreML
import Foundation

// MARK: - PCMFrame
/// 80 ms of mono PCM @ 24 kHz (1920 samples). The unit Mimi emits per autoregressive step. Phase 1's StreamingPlayer will consume these directly.
nonisolated struct PCMFrame: Sendable {
    let samples: [Float]
    let isFinal: Bool
}

// MARK: - SynthesisOptions
/// Defaults match the Python pocket-tts reference (`default_parameters.py`):
///   DEFAULT_TEMPERATURE = 0.7
///   DEFAULT_NOISE_CLAMP = None  → represented here as Optional<Float>; nil
///                                  means no truncation of the sampled normal.
nonisolated struct SynthesisOptions: Sendable {
    var maxFrames: Int = 256
    var framesAfterEOS: Int = 1
    var temperature: Float = 0.7
    var noiseClamp: Float? = nil

    /// Per-chunk SentencePiece-token budget for the sentence-aware splitter. Smaller = shorter chunks = less per-chunk AR error accumulation, at the cost of more chunk-boundary resets. Python's reference uses 50 (matching the fp32 model's tolerance); our Core ML build is fp16 and may benefit from a smaller value on long-sentence inputs. Surfaced as a Settings slider so the user can tune per script. Range used by the UI: 15–50.
    var chunkTokenBudget: Int = 50

    /// Phase 9. When `true` and the renderer's per-segment synthesis runs longer than its source-timed slot, the renderer time-compresses the segment (pitch-preserving, via `WSOLATimeCompressor`) so the new voice lands inside the original timing instead of being hard-clipped mid-syllable. Defaults to ON; surfaced in the Voice Changer + Speaker Isolator sheets as "Match original speaking pace". Has no effect outside the timeline-aligned render path (single-voice streaming, multi-talk script mode don't run the gate).
    var matchOriginalPace: Bool = true

    /// Optional deterministic seed for the per-frame noise draw. When set, the whole synthesis is driven by a `SeededGenerator(seed:)` so the same seed + same text yields identical audio across runs/launches. `nil` (the default) preserves the prior stochastic behavior — the engine seeds a generator from a fresh random value each call, so unseeded voices still vary run-to-run. Only the streaming synthesis paths (Single Voice, Multi-Talk, Chat, Ensemble, Read-Aloud) set this, and only for imported voices; stock voices leave it nil.
    var seed: UInt64? = nil

    init() {}
}

// MARK: - SlowSynthesis
/// The one limit for "speech is taking too long to start". A warm model needs well under a second, so past this macOS is most likely rebuilding its GPU programs (MAVS-7). Shared by the engine's log, the idle warm-up's log and the status line.
nonisolated enum SlowSynthesis {
    static let limit: Duration = .seconds(2)
}

// MARK: - TTSEngineError
enum TTSEngineError: Error, CustomStringConvertible {
    case voiceNotFound(String)
    case textOverflow(actualTokens: Int, max: Int)
    case stateBufferDtypeMismatch(name: String, actual: MLMultiArrayDataType)
    case missingOutput(String)

    var description: String {
        switch self {
        case let .voiceNotFound(id):
            return "voice id '\(id)' not in bundled catalog"
        case let .textOverflow(actual, max):
            return "encoded \(actual) tokens; prompt_phase accepts at most \(max)"
        case let .stateBufferDtypeMismatch(name, actual):
            return "state buffer \(name) has unexpected dtype \(actual); expected float16"
        case let .missingOutput(name):
            return "model output '\(name)' missing"
        }
    }
}

//
//  TTSEngine.swift
//  mimika-ai-voice-studio
//

import CoreML
import Foundation
import os

// MARK: - Pipeline constants (must match the conversion-project scripts)
extension TTSEngine {

    /// Nested so the short name works in every TTSEngine file and nowhere else. Nonisolated so the nonisolated methods can read it.
    nonisolated enum K {
        static let nLayers = 6
        static let nHeads = 16
        static let dHead = 64
        static let maxSeq = 512
        static let ldim = 32
        static let tTextMax = 128
        static let mimiOffsetPerFrame: Int32 = 16
        static let mimiPCMPerFrame = 1920
        /// Output sample rate of the Mimi decoder. Used to size pause silence segments by seconds → samples.
        static let sampleRate = 24_000
        /// 80 ms linear fade window applied at pause boundaries. Matches Python's `int(0.08 * self.sample_rate)` at `tts_model.py:497`. At 24 kHz that's exactly one Mimi PCM frame — convenient.
        static let fadeSamples = Int(0.08 * Double(sampleRate))

        /// Per-chunk SentencePiece-token budget for the sentence-aware splitter. Matches Python `max_nb_tokens_in_a_chunk = 50` in `split_into_best_sentences` — empirically tuned to keep cumulative AR error from compounding at the back end of long generations. Smaller than the model's 128-token hard limit on purpose; packing fewer tokens per chunk gives noticeably better prosody on multi-sentence input.
        static let chunkTokenBudget = 50

        /// EOS-decision smoothing (P-EOS-2). The Core ML CaLM model exposes the raw `eos_logit` as a third output post the conversion-side rebuild that addressed fp16 AR drift. The CaLM model uses an internal threshold of -4.0 (matching `is_eos`), but the fp16- perturbed logit can spike above threshold transiently before settling — the canonical apples-to-apples trace showed CM's single-frame "fire" at step 32 while the fp32 reference didn't fire until step 35.
        ///
        /// Smoothing rule: `eos_logit > eosLogitThreshold` for `eosConsecutiveFrames` steps in a row, or one step above `eosStrongLogit`. See `EndOfSpeechDetector`.
        static let eosLogitThreshold: Float = -4.0
        static let eosConsecutiveFrames = 2
        static let eosStrongLogit: Float = 0
        /// Steps from the first signal to the committed end. The model's signal can lead the last sound by a few frames, so the end never moves earlier than this.
        static let eosSettleFrames = 2

        /// Diagnostic: log per-step `eos_logit` trajectory for every AR chunk to the console. Format mirrors the conversion project's `probe_eos_apples_to_apples.py` table so traces can be pasted straight into the agent's analysis pipeline. Off by default (verbose — hundreds of lines per synthesize call); flip true when investigating EOS/tail issues against captured user audio.
        static let eosTraceEnabled = false

        /// Persisted chunk timings (`print` is discarded outside Xcode). Pairs with StreamingPlayer's "Playback" category to tell a slow Core ML prediction apart from a stalled audio device after a long idle on macOS 27.
        static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.slaughters85j.pocket-tts-macos", category: "Synthesis")
        /// A prompt phase or first CaLM step slower than this is logged as an error. Warm runs take ~100 ms and ~25 ms respectively.
        static let slowPredictionMs = SlowSynthesis.limit / .milliseconds(1)
    }
}

// MARK: - TTSEngine
/// Actor-isolated TTS pipeline. One instance per app run; lifecycle-managed by whoever spawns it (in Phase 0c that's the XCTest; later, the SwiftUI shell).
actor TTSEngine: TTSEngineProtocol {

    // MARK: Loaded models + assets
    let promptModel: MLModel
    let calmModel: MLModel
    let mimiModel: MLModel
    private let voices: [String: LoadedVoice]
    let tokenizer: Tokenizer

    // MARK: - Init
    init(tokenizer: Tokenizer? = nil) async throws {
        // Default to the real vendored SentencePiece tokenizer (Phase 2+3 upgrade from the Phase 0c FixedPhraseTokenizer). Tests can still inject a FixedPhraseTokenizer for hermetic engine validation.
        self.tokenizer = try tokenizer ?? SentencePieceTokenizer()

        // Per-model compute units, matching what the conversion proved works:
        //   prompt_phase rejects ANE (multi-position SDPA → ANECompile FAILED) calm + mimi both target ALL so ANE picks up where it can
        let cuAll = MLModelConfiguration(); cuAll.computeUnits = .all
        let cuNoANE = MLModelConfiguration(); cuNoANE.computeUnits = .cpuAndGPU

        // ModelPaths returns .mlmodelc URLs — Xcode pre-compiled the packages at build time, so we skip the harness's runtime MLModel.compileModel step and load directly. Saves 1–3 s of cold-start.
        let promptURL = try ModelPaths.promptPhase()
        let calmURL = try ModelPaths.calmStateful()
        let mimiURL = try ModelPaths.mimiStateful()

        self.promptModel = try MLModel(contentsOf: promptURL, configuration: cuNoANE)
        self.calmModel = try MLModel(contentsOf: calmURL, configuration: cuAll)
        self.mimiModel = try MLModel(contentsOf: mimiURL, configuration: cuAll)

        // Voices: parse all bundled safetensors files into memory once. ~408 MB resident; switching voices then becomes a pointer + 12 buffer writes.
        self.voices = try VoiceLoader.loadAll()
    }

    // MARK: - Public catalog
    nonisolated func availableVoiceIDs() -> [String] {
        // Read from the bundle, not the in-memory catalog, so this works before init returns (e.g. UI populating a picker concurrently). Falls back to an empty list if anything goes wrong; engine init will surface errors.
        (try? ModelPaths.allVoiceKVStateFiles().map { $0.deletingPathExtension().lastPathComponent }) ?? []
    }

    // MARK: - Synthesis (streaming)
    /// Streams 80 ms PCM frames as the model produces them. `nonisolated` so callers can do `for await f in engine.synthesize(...)` without an extra await hop. Errors during synthesis are logged to stderr and end the stream early.
    nonisolated func synthesize(text: String, voiceID: String, options: SynthesisOptions = SynthesisOptions()) -> AsyncStream<PCMFrame> {
        AsyncStream { continuation in
            // When the consumer's Task is cancelled (or its iterator is dropped), `onTermination` fires. We flip the cancel flag here so the producer's AR loop notices on its next check. Without this, the unstructured `Task { ... }` below keeps running long after the user hit stop.
            let cancel = CancellationFlag()
            continuation.onTermination = { _ in cancel.cancel() }
            Task {
                // Register with the app-wide quiescence gate BEFORE the first model call so applicationShouldTerminate can drain in-flight predictions instead of racing exit()'s MPSGraph static teardown (see SynthesisQuiescence in SynthesisCancellation.swift).
                SynthesisQuiescence.shared.begin(cancel)
                defer { SynthesisQuiescence.shared.end(cancel) }
                do {
                    try await self.runSynthesis(text: text, voiceID: voiceID, options: options, continuation: continuation, cancel: cancel)
                } catch {
                    FileHandle.standardError.write(Data("synthesize failed: \(error)\n".utf8))
                }
                continuation.finish()
            }
        }
    }

    // MARK: - Actor-isolated synthesis pipeline
    private func runSynthesis(
        text: String,
        voiceID: String,
        options: SynthesisOptions,
        continuation: AsyncStream<PCMFrame>.Continuation,
        cancel: CancellationFlag
    ) throws {
        let wallStart = CFAbsoluteTimeGetCurrent()
        print("[PocketTTS] ── synthesis start ──")
        print("[PocketTTS] voice: \(voiceID), text: \(text.count) chars")

        let t0 = CFAbsoluteTimeGetCurrent()
        let voice: LoadedVoice
        if voiceID.hasPrefix("imported:") {
            let importID = String(voiceID.dropFirst("imported:".count))
            voice = try loadImportedVoice(importID: importID)
        } else {
            guard let bundled = voices[voiceID] else {
                throw TTSEngineError.voiceNotFound(voiceID)
            }
            voice = bundled
        }
        let voiceMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        print("[PocketTTS] voice load: \(String(format: "%.1f", voiceMs))ms (T_voice=\(voice.tVoice))")

        // P0-4: parse `[Xs]` pause markers FIRST, before normalization. Mirrors Python's `parse_pause_markers(text_to_generate)` call at the top of `generate_audio_stream`. Single-Voice users can now drop `[1.5s]` etc. in their input and we'll emit silence + apply 80 ms boundary fades to the audio around it.
        let segments = TextNormalizer.parsePauseMarkers(text)
        if segments.count > 1 {
            print("[PocketTTS] parsed \(segments.count) segments (\(segments.filter(\.isPause).count) pauses)")
        }

        // Identify the index of the absolute final TEXT segment so the AR-loop final-frame contract (Bug 1's fix) still fires correctly: `isFinal=true` lands on the last frame of the last chunk of the last text segment, regardless of trailing pause / silence frames.
        let lastTextSegmentIndex = segments.lastIndex(where: {
            if case .text = $0 { return true } else { return false }
        }) ?? -1

        // One generator drives the entire synthesis so the noise draw is reproducible under a supplied seed. When no seed is given we seed from a fresh random value — identical to the old per-frame system RNG in outcome (stochastic), but funneled through one code path.
        var rng = SeededGenerator(seed: options.seed ?? UInt64.random(in: .min ... .max))

        for (segIdx, segment) in segments.enumerated() {
            if cancel.isCancelled {
                print("[PocketTTS] cancelled before segment \(segIdx + 1)/\(segments.count)")
                break
            }
            switch segment {
            case let .text(body):
                let prevIsPause = segIdx > 0 && segments[segIdx - 1].isPause
                let nextIsPause = segIdx + 1 < segments.count && segments[segIdx + 1].isPause
                let isLastTextSegment = segIdx == lastTextSegmentIndex
                try runTextSegment(
                    text: body,
                    voice: voice,
                    options: options,
                    continuation: continuation,
                    cancel: cancel,
                    isLastTextSegment: isLastTextSegment,
                    prevIsPause: prevIsPause,
                    nextIsPause: nextIsPause,
                    rng: &rng
                )
            case let .pause(seconds):
                yieldSilence(seconds: seconds, continuation: continuation, cancel: cancel)
            }
        }

        let wallTotal = CFAbsoluteTimeGetCurrent() - wallStart
        print("[PocketTTS] total wall: \(String(format: "%.2f", wallTotal))s, \(String(format: "%.1f", Double(text.count) / wallTotal)) chars/s")
        print("[PocketTTS] ── synthesis end ──")
    }

    // MARK: - Per-text-segment dispatch

    /// Drives the existing chunker + AR loop for ONE text segment (one element from `parsePauseMarkers`'s output that's a `.text(...)` case). Adds a 1-frame buffer wrapped around the AR yields so we can apply an 80 ms linear fade-out to the LAST PCM frame of the segment when a pause follows. Fade-in to the first frame is applied inline when a pause preceded.
    ///
    /// Latency cost: the buffer delays every yield by one frame (80 ms). The user perceives a slightly later start to playback but it's well below the human-perception threshold and Python's reference implementation has the same delay by design.
    private func runTextSegment(
        text: String,
        voice: LoadedVoice,
        options: SynthesisOptions,
        continuation: AsyncStream<PCMFrame>.Continuation,
        cancel: CancellationFlag,
        isLastTextSegment: Bool,
        prevIsPause: Bool,
        nextIsPause: Bool,
        rng: inout SeededGenerator
    ) throws {
        let normalized = TextNormalizer.normalize(text)
        let chunks = splitForTokenLimit(normalized, budget: options.chunkTokenBudget)
        print("[PocketTTS] split into \(chunks.count) chunk(s) (budget \(options.chunkTokenBudget))")

        // One-frame buffer. `pending` holds the most recently produced PCM frame; we yield it on the NEXT frame's arrival, which means by the time the chunk loop exits, exactly one frame is still buffered. That's where the optional fade-out goes.
        var pending: PCMFrame? = nil
        var isFirstFrameOfSegment = true

        let chunkYield: (PCMFrame) -> Void = { incoming in
            // Apply fade-in to the absolute first audio frame of this text segment when a pause immediately preceded.
            var prepared = incoming
            if isFirstFrameOfSegment && prevIsPause {
                prepared = PCMFrame(
                    samples: Self.applyLinearFadeIn(prepared.samples, fadeSamples: K.fadeSamples),
                    isFinal: prepared.isFinal
                )
            }
            isFirstFrameOfSegment = false

            if let prev = pending {
                continuation.yield(prev)
            }
            pending = prepared
        }

        for (i, chunk) in chunks.enumerated() {
            if cancel.isCancelled {
                print("[PocketTTS] cancelled before chunk \(i + 1)/\(chunks.count)")
                break
            }
            if chunks.count > 1 { print("[PocketTTS] chunk \(i + 1)/\(chunks.count)") }
            // The absolute-last-frame `isFinal=true` contract: only set when this is the last chunk of the last text segment. Pause-segment silence frames never trigger isFinal.
            let isLastChunk = isLastTextSegment && (i == chunks.count - 1)
            try runSynthesisChunk(
                text: chunk,
                voice: voice,
                options: options,
                yield: chunkYield,
                cancel: cancel,
                isLastChunk: isLastChunk,
                rng: &rng
            )
        }

        // Flush the buffered final frame with optional fade-out when a pause follows. Mirrors `tts_model.py:556-562`.
        if let final = pending {
            let out: PCMFrame
            if nextIsPause {
                out = PCMFrame(
                    samples: Self.applyLinearFadeOut(final.samples, fadeSamples: K.fadeSamples),
                    isFinal: final.isFinal
                )
            } else {
                out = final
            }
            continuation.yield(out)
        }
    }

    /// Emits zero-filled PCM frames totalling at least `seconds` of silence, in 1920-sample chunks (one PCMFrame each). Polls the cancellation flag between frames so a long pause doesn't block the stop button. Always uses `isFinal: false` — even if the pause is the very last segment, the audio that preceded it already raised isFinal on its actual final frame.
    private nonisolated func yieldSilence(
        seconds: Double,
        continuation: AsyncStream<PCMFrame>.Continuation,
        cancel: CancellationFlag
    ) {
        let totalSamples = max(0, Int((seconds * Double(K.sampleRate)).rounded()))
        if totalSamples == 0 { return }
        let frameSize = K.mimiPCMPerFrame
        let zeros = [Float](repeating: 0, count: frameSize)
        var emitted = 0
        while emitted < totalSamples {
            if cancel.isCancelled {
                print("[PocketTTS] silence cancelled at \(emitted)/\(totalSamples) samples")
                return
            }
            let remaining = totalSamples - emitted
            if remaining >= frameSize {
                continuation.yield(PCMFrame(samples: zeros, isFinal: false))
                emitted += frameSize
            } else {
                // Tail partial frame.
                continuation.yield(PCMFrame(samples: [Float](repeating: 0, count: remaining), isFinal: false))
                emitted += remaining
            }
        }
    }

    // MARK: - Imported voice loading

    private var importedVoiceCache: [String: LoadedVoice] = [:]

    private func loadImportedVoice(importID: String) throws -> LoadedVoice {
        if let cached = importedVoiceCache[importID] { return cached }

        // Read the persisted KV path from the voice catalog JSON on disk. Can't access @MainActor VoiceManager from this actor, so we parse the catalog file directly.
        let kvPath = try Self.findImportedVoiceKVPath(importID: importID)

        let voice = try VoiceLoader.loadVoice(from: kvPath)
        importedVoiceCache[importID] = voice
        print("[TTSEngine] loaded imported voice \(importID) (T_voice=\(voice.tVoice))")
        return voice
    }

    private nonisolated static func findImportedVoiceKVPath(importID: String) throws -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = appSupport.appendingPathComponent("pocket-tts-macos", isDirectory: true)

        // Resolve the active voices directory. VoiceManager.init runs a one-shot fish-voices/ → saved-voices/ migration; if that already ran (or this is a fresh install) we use saved-voices/. The legacy fallback covers the unlikely race where this engine path fires before VoiceManager has been touched.
        let savedDir = appDir.appendingPathComponent("saved-voices", isDirectory: true)
        let legacyDir = appDir.appendingPathComponent("fish-voices", isDirectory: true)
        let fm = FileManager.default
        let voicesDir = fm.fileExists(atPath: savedDir.path) ? savedDir : legacyDir
        let catalogURL = voicesDir.appendingPathComponent("voices.json")

        // Try reading persisted path from catalog. voices.json stores basenames (post step-2 path migration); legacy data may have absolutes. lastPathComponent normalizes either case, then we resolve against the active voicesDir.
        if let data = try? Data(contentsOf: catalogURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let voices = try? decoder.decode([Voice].self, from: data),
               let voice = voices.first(where: { $0.id == importID }),
               let storedKV = voice.pocketTTSKVPath
            {
                let basename = (storedKV as NSString).lastPathComponent
                let kvURL = voicesDir.appendingPathComponent(basename)
                if fm.fileExists(atPath: kvURL.path) {
                    return kvURL
                }
            }
        }

        // Fallback to conventional path
        let fallback = voicesDir.appendingPathComponent("\(importID)_kv.safetensors")
        guard fm.fileExists(atPath: fallback.path) else {
            throw TTSEngineError.voiceNotFound("imported:\(importID) — KV not found")
        }
        return fallback
    }

    // MARK: - Text splitting

    /// Split `text` into chunks suitable for separate AR generations. `budget` is the per-chunk SentencePiece-token target (caller-supplied, driven by the app-level setting). Uses the SentencePiece-aware chunker for `SentencePieceTokenizer`; falls back to a single chunk for the test-only `FixedPhraseTokenizer` (its phrase is already small enough to fit).
    ///
    /// Two-pass design. The sentence-aware chunker packs to `budget` and can return individual chunks larger than that when a single sentence exceeds it — including the pathological case of an LLM emitting a run-on with no internal `.`/`!`/`?`. The second pass flat-maps any chunk that's still over the model's hard `K.tTextMax` limit through `subdivideIfNeeded`, which falls back to comma/semicolon/colon boundaries, then word boundaries, then a hard token-index cut. Leave a small headroom (`-8`) below `K.tTextMax` so the per-chunk `TextPreprocessor.prepareTextPrompt` has room to pad short chunks with 8 leading spaces if it wants to.
    private func splitForTokenLimit(_ text: String, budget: Int) -> [String] {
        guard let sp = tokenizer as? SentencePieceTokenizer else { return [text] }
        let sentenceChunks = sp.splitIntoBestSentences(text, maxTokensPerChunk: budget)
        let withFit = sentenceChunks.flatMap {
            sp.subdivideIfNeeded($0, maxTokens: K.tTextMax - 8)
        }
        return withFit.isEmpty ? [text] : withFit
    }
}

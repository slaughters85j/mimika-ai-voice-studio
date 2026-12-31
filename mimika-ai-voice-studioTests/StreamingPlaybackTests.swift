//
//  StreamingPlaybackTests.swift
//  mimika-ai-voice-studioTests
//
//  Phase 1 acceptance:
//    1. StreamingPlayer routes an engine AsyncStream<PCMFrame> to real speakers. (User listens during xcodebuild test.)
//    2. AACEncoder produces readable compressed files.

import AVFoundation
import XCTest
@testable import mimika_ai_voice_studio

// `nonisolated` keeps this test off the main actor, so its synchronous `StreamingPlayer()` construction (engine attach/connect/prepare) doesn't run on the main thread. NOTE: XCTest still invokes `async` test methods at `user-initiated` QoS regardless of isolation, so this attribute does NOT lower the test's QoS. The priority inversion that used to fire here was fixed at the source — StreamingPlayer's awaited control-queue hops no longer pin themselves below the caller with `.enforceQoS` — not by changing test isolation.
nonisolated final class StreamingPlaybackTests: XCTestCase {

    // MARK: - Shared canonical phrase
    private let testPhrase = "Hello world, this is a Core ML conversion test."
    private let testVoiceID = "cosette"

    // MARK: - Audible playback test
    /// Synthesizes the canonical phrase and plays it through the default output device. The test passes if the call completes without error in a reasonable bound. The *real* acceptance is the user hearing it — this test is intended to be run interactively, the same way Phase 0c's listening check worked.
    func test_streamingPlayer_playsAudibleAudio() async throws {
        let engine = try await TTSEngine()
        let player = try StreamingPlayer()

        print("================================================================")
        print("🔊 LISTENING CHECK")
        print("   You should hear the '\(testVoiceID)' voice say:")
        print("   \"\(testPhrase)\"")
        print("================================================================")

        let stream = engine.synthesize(text: testPhrase, voiceID: testVoiceID)

        let start = Date()
        try await player.play(stream: stream)
        let elapsed = Date().timeIntervalSince(start)

        // Audio is ~3 s; with sub-second synthesis lead-in we expect ~3–4 s wall time. Anything > 10 s indicates either a stall or that the stream never closed properly.
        XCTAssertLessThan(elapsed, 10.0, "playback took unreasonably long: \(elapsed)s")
        print("✓ playback completed in \(String(format: "%.2f", elapsed))s")
    }

    // MARK: - Stalled-output recovery
    /// Drives the watchdog's restart-and-requeue on a healthy engine partway through an utterance — the path a stalled device takes on macOS 27 after a long idle. The utterance is re-queued from the top, so it must still finish, and `play()` must return once without throwing (a drain callback flushed by the restart must not end it early or hang it).
    func test_restartAndRequeue_midUtterance_stillDrains() async throws {
        let engine = try await TTSEngine()
        let player = try StreamingPlayer()

        let stream = engine.synthesize(text: testPhrase, voiceID: testVoiceID)
        let start = Date()
        async let playback: Void = player.play(stream: stream)

        try await Task.sleep(for: .milliseconds(600))
        await player.restartEngineAndRequeue()

        try await playback
        let elapsed = Date().timeIntervalSince(start)
        // ~3.4 s of audio, restarted 0.6 s in and replayed from the top: about 4–5 s. A hang trips the test-plan timeout instead.
        XCTAssertLessThan(elapsed, 10.0, "recovered playback took unreasonably long: \(elapsed)s")
        XCTAssertGreaterThan(elapsed, 3.0, "play() returned before the re-queued audio could have played: \(elapsed)s")
        print("✓ recovered playback completed in \(String(format: "%.2f", elapsed))s")
    }

    // MARK: - AAC file export test
    /// Synthesizes once and writes AAC to the sandbox temp dir, verifying the file is non-trivial and parses cleanly via AVAudioFile.
    ///
    /// MP3 export was originally planned for Phase 1 but turned out to be unsupported by AVAssetWriter on macOS (no native MP3 encoder ships in CoreAudio/AVFoundation as of macOS 26). It's deferred to a later phase if/when we want to vendor LAME or a similar third-party encoder.
    func test_aacEncoder_writesReadableFile() async throws {
        let engine = try await TTSEngine()

        var samples: [Float] = []
        for await frame in engine.synthesize(text: testPhrase, voiceID: testVoiceID) {
            samples.append(contentsOf: frame.samples)
        }
        XCTAssertGreaterThan(samples.count, 24_000, "expected >1s of source audio")

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        let aacURL = tmp.appendingPathComponent("mimika-ai-voice-studio-test.m4a")

        try await AACEncoder.write(samples: samples, to: aacURL, sampleRate: 24_000)

        // Size sanity: 64 kbps × ~3 s ≈ 24 KB. Anything < 5 KB is suspicious.
        let aacSize = try FileManager.default.attributesOfItem(atPath: aacURL.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(aacSize, 5_000, "AAC output suspiciously small: \(aacSize) bytes")

        // Roundtrip sanity: AVAudioFile must open and report about the same length as the source.
        let aacFile = try AVAudioFile(forReading: aacURL)
        XCTAssertEqual(Double(aacFile.length), Double(samples.count), accuracy: 4_096, "AAC length should match the source length")

        print("================================================================")
        print("✓ AAC: \(aacURL.path)  (\(aacSize) bytes, \(aacFile.length) frames @ \(Int(aacFile.fileFormat.sampleRate)) Hz)")
        print("  Optional cross-check:")
        print("    afplay '\(aacURL.path)'")
        print("================================================================")
    }

    /// Writes a stereo file with a different tone and level on each side, then reads it back. Catches swapped channels, a wrong frame size, and a wrong length. Silent, since it only touches files.
    func test_aacEncoder_stereoKeepsChannelsApart() async throws {
        let rate = 44_100
        let left = (0..<rate).map { 0.5 * sin(2 * Float.pi * 440 * Float($0) / Float(rate)) }
        let right = (0..<rate).map { 0.25 * sin(2 * Float.pi * 880 * Float($0) / Float(rate)) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-stereo-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }

        try await AACEncoder.write(audioBuffer: .stereo(left: left, right: right, sampleRate: rate), to: url, quality: .music)

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        XCTAssertEqual(Double(file.length), Double(rate), accuracy: 4_096, "one second in should be about one second out")
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        // The middle half second avoids the codec's edges.
        func rms(_ channel: Int) -> Float {
            let middle = UnsafeBufferPointer(start: channels[channel] + rate / 4, count: rate / 2)
            return sqrt(middle.reduce(0) { $0 + $1 * $1 } / Float(middle.count))
        }
        XCTAssertEqual(rms(0), 0.5 / Float(2).squareRoot(), accuracy: 0.02)
        XCTAssertEqual(rms(1), 0.25 / Float(2).squareRoot(), accuracy: 0.02)
    }
}

//
//  IdleWarmupTests.swift
//  mimika-ai-voice-studioTests
//
//  The idle warm-up (MAVS-7) and the end-of-clip rule for the preview players (MAVS-54).
//

import Synchronization
import XCTest
@testable import mimika_ai_voice_studio

@MainActor
final class IdleWarmupTests: XCTestCase {

    /// Counts runs and remembers how short each one was asked to be. `fails` ends the stream with no audio, which is how the real engine reports an error.
    private final class CountingEngine: TTSEngineProtocol {
        private let requests = Mutex<[Int]>([])
        private let fails: Bool
        private let runTime: Duration
        init(fails: Bool = false, runTime: Duration = .zero) {
            self.fails = fails
            self.runTime = runTime
        }
        nonisolated var maxFrames: [Int] { requests.withLock { $0 } }

        nonisolated func availableVoiceIDs() -> [String] { ["alba"] }
        nonisolated func synthesize(
            text: String, voiceID: String, options: SynthesisOptions
        ) -> AsyncStream<PCMFrame> {
            requests.withLock { $0.append(options.maxFrames) }
            let (fails, runTime) = (fails, runTime)
            return AsyncStream { continuation in
                Task {
                    try? await Task.sleep(for: runTime)
                    if !fails { continuation.yield(PCMFrame(samples: [0], isFinal: true)) }
                    continuation.finish()
                }
            }
        }
    }

    // MARK: Warm-up

    func test_run_makesOneVeryShortSynthesis() async {
        let engine = CountingEngine()
        await IdleWarmup(engine: engine, isBusy: { false }).run(reason: "test")
        XCTAssertEqual(engine.maxFrames.count, 1)
        XCTAssertLessThanOrEqual(engine.maxFrames[0], 10)
    }

    func test_run_skipsWhileRealSpeechIsBeingMade() async {
        let engine = CountingEngine()
        await IdleWarmup(engine: engine, isBusy: { true }).run(reason: "test")
        XCTAssertTrue(engine.maxFrames.isEmpty)
    }

    func test_return_warmsUpOnlyAfterTheGracePeriod() async {
        let engine = CountingEngine()
        await IdleWarmup(engine: engine, returnGrace: .seconds(60), isBusy: { false }).runOnReturn(reason: "test")
        XCTAssertTrue(engine.maxFrames.isEmpty, "a quick app switch does nothing")

        await IdleWarmup(engine: engine, returnGrace: .zero, isBusy: { false }).runOnReturn(reason: "test")
        XCTAssertEqual(engine.maxFrames.count, 1)
    }

    func test_timer_repeatsUntilStopped() async throws {
        let engine = CountingEngine()
        let warmup = IdleWarmup(engine: engine, interval: .milliseconds(20), isBusy: { false })
        warmup.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.maxFrames.count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(engine.maxFrames.count, 3)

        warmup.stop()
        try await Task.sleep(for: .milliseconds(50))
        let afterStop = engine.maxFrames.count
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(engine.maxFrames.count, afterStop)
    }

    /// A failed run must not count as a warm-up, or the next return would skip its turn and the user would wait.
    func test_failedRun_doesNotCountAsAWarmup() async throws {
        for (fails, expectedRuns) in [(true, 2), (false, 1)] {
            let engine = CountingEngine(fails: fails)
            let warmup = IdleWarmup(engine: engine, returnGrace: .milliseconds(300), isBusy: { false })
            try await Task.sleep(for: .milliseconds(350))
            await warmup.runOnReturn(reason: "first")
            await warmup.runOnReturn(reason: "second")
            XCTAssertEqual(engine.maxFrames.count, expectedRuns, "fails: \(fails)")
        }
    }

    func test_overlappingRuns_makeOnlyOneSynthesis() async {
        let engine = CountingEngine(runTime: .milliseconds(200))
        let warmup = IdleWarmup(engine: engine, isBusy: { false })
        let first = Task { await warmup.run(reason: "first") }
        let second = Task { await warmup.run(reason: "second") }
        _ = await (first.value, second.value)
        XCTAssertEqual(engine.maxFrames.count, 1)
    }

    /// Catches someone giving the warm-up a player directly. What keeps it silent is that `run` throws every frame away.
    func test_holdsNothingThatCanPlayAudio() {
        let warmup = IdleWarmup(engine: CountingEngine(), isBusy: { false })
        for child in Mirror(reflecting: warmup).children {
            XCTAssertFalse(child.value is StreamingPlayer, child.label ?? "")
            XCTAssertFalse(child.value is any ChatAudioPlaying, child.label ?? "")
        }
    }

    // MARK: Preview player

    func test_playbackProgress_endsWhenThePlayerStopsAtZero() {
        let ended = PlaybackProgress(isPlaying: false, currentTime: 0, duration: 4)
        XCTAssertTrue(ended.finished)
        XCTAssertEqual(ended.time, 4)
    }

    func test_playbackProgress_followsThePlayerWhilePlaying() {
        let playing = PlaybackProgress(isPlaying: true, currentTime: 1.5, duration: 4)
        XCTAssertFalse(playing.finished)
        XCTAssertEqual(playing.time, 1.5)
    }
}

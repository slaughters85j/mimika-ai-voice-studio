//
//  SpokenTurnRunnerTests.swift
//  mimika-ai-voice-studioTests
//
//  Phase 0 happy-path for the extracted spoken-turn kernel. Exercises the text-only path (speak: false) so no audio device is touched: the LLM is stubbed via LLMStubURLProtocol (see LocalLLMClientTests) and the engine is a no-op stub. Verifies the runner accumulates the full text, surfaces deltas, counts sentences, and collects no audio when not speaking.
//

import XCTest
@testable import mimika_ai_voice_studio

@MainActor
final class SpokenTurnRunnerTests: XCTestCase {

    private struct StubEngine: TTSEngineProtocol {
        nonisolated func availableVoiceIDs() -> [String] { ["cosette"] }
        nonisolated func synthesize(
            text: String, voiceID: String, options: SynthesisOptions
        ) -> AsyncStream<PCMFrame> {
            AsyncStream { $0.finish() }
        }
    }

    override func setUp() {
        super.setUp()
        LLMStubURLProtocol.reset()
    }

    private func makeStubClient() -> LocalLLMClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LLMStubURLProtocol.self]
        return LocalLLMClient(
            baseURL: URL(string: "http://localhost:1234")!,
            session: URLSession(configuration: config)
        )
    }

    private func sse(_ content: String) -> Data {
        let escaped = content.replacingOccurrences(of: "\"", with: "\\\"")
        let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"\(escaped)\"}}]}\n\n"
        return Data((chunk + "data: [DONE]\n\n").utf8)
    }

    func test_run_textOnly_accumulatesTextAndCountsSentences() async throws {
        let text = "Hello there, this is the first sentence. And here is the second one."
        LLMStubURLProtocol.setResponse(sse(text))

        let player = try StreamingPlayer()
        let runner = SpokenTurnRunner(
            engine: StubEngine(),
            player: player,
            makeClient: { [self] in .local(makeStubClient()) }
        )

        var deltas = ""
        let request = SpokenTurnRunner.Request(
            messages: [ChatMessage(role: .user, content: "go")],
            model: "m",
            systemPrompt: "be brief",
            temperature: 0.5,
            voiceID: "cosette",
            options: SynthesisOptions(),
            speak: false,
            collectSamples: false
        )

        let result = await runner.run(
            request,
            stripBracketedTags: true,
            onTextDelta: { deltas += $0 }
        )

        XCTAssertEqual(result.text, text)
        XCTAssertEqual(deltas, text)
        XCTAssertGreaterThanOrEqual(result.sentencesSpoken, 1)
        XCTAssertTrue(result.samples.isEmpty, "text-only run must not collect audio")
    }

    // MARK: - Voice level (MAVS-23)

    /// A voice set to -10 dB must come out 6 dB louder than the -16 dB baseline, in the samples Multi-Talk export collects.
    func test_run_collectedSamplesCarryTheVoiceLevel() async throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try WAVEncoder.write(samples: (0..<24_000).map { sin(Float($0) * 0.05) * 0.2 }, to: wav)
        let voice = try VoiceManager.shared.importVoice(from: wav, name: "Runner level \(UUID().uuidString)")
        defer { VoiceManager.shared.deleteVoice(id: voice.id) }
        VoiceManager.shared.setRmsTargetDB(-10, for: voice.id)

        LLMStubURLProtocol.setResponse(sse("Hello there, this is one full sentence."))
        // Far too quiet to hear, because this test really plays the audio.
        let level: Float = 0.0001
        let runner = SpokenTurnRunner(
            engine: MockTTSEngine(fillValue: level),
            player: try StreamingPlayer(),
            makeClient: { [self] in .local(makeStubClient()) }
        )
        let request = SpokenTurnRunner.Request(
            messages: [ChatMessage(role: .user, content: "go")],
            model: "m",
            systemPrompt: "be brief",
            temperature: 0.5,
            voiceID: voice.id,
            options: SynthesisOptions(),
            speak: true,
            collectSamples: true
        )
        let result = await runner.run(request, stripBracketedTags: true, onTextDelta: { _ in })

        let first = try XCTUnwrap(result.samples.first)
        XCTAssertEqual(first / level, pow(10, 6.0 / 20.0), accuracy: 0.001)
    }
}

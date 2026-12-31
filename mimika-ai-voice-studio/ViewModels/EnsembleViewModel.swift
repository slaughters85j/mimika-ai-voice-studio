//
//  EnsembleViewModel.swift
//  mimika-ai-voice-studio
//
//  Drives Ensemble Mode: a cast of personas plus the user hold one shared, autonomous conversation. Each turn runs through the shared SpokenTurnRunner (the same LLM -> SentenceDetector -> TTS -> player pipeline the solo Chat uses), with the speaker rotated by the Conductor and the transcript rendered from each speaker's point of view (see EnsembleViewModel+Context).
//
//  Loop ownership: a single @MainActor `loopTask` owns the run. Each turn is awaited fully (the conversation is a dependency chain — turn N+1 needs N), so the loop never picks a new speaker mid-turn. All transcript state lives on the main actor.

import Foundation
import Observation

@MainActor
@Observable
final class EnsembleViewModel {

    // MARK: - Transcript + cast
    /// Stored so the Chair Compact meter can disable without observing `turns` (mutating a turn's content would otherwise rebuild glass every token).
    var hasTurns: Bool = false
    var turns: [EnsembleTurn] = [] {
        didSet {
            let next = !turns.isEmpty
            if hasTurns != next { hasTurns = next }
        }
    }
    var cast: [Persona] = []
    var userPeer = UserPeer()
    /// Quick-pick names the human can speak as mid-conversation. Seeded from Cast & Settings (`userPeer`); green-+ adds more. Selecting one overrides the active peer name (and the saved cast). Session roster — not its own SwiftData entity; the active name still persists via `userPeerName`.
    var userCharacterRoster: [String] = []
    /// Draft voice IDs for Open-in-Multi-Talk mapping (`character display name` → voiceID). Seeded when the map sheet opens; remembered for the session.
    var multiTalkUserVoiceDraft: [String: String] = [:]
    var scene: String = ""
    var mood: String = ""

    // MARK: - Run control
    var currentSpeakerID: UUID?
    var runState: RunState = .idle
    var advanceMode: AdvanceMode = .step
    var turnOrder: TurnMode = .director
    var rngMode: RNGMode = .shuffleOnce
    /// Scene-first = prefer playing out the set scene+mood (default). Free = wild cards / digressions welcome; the human's lines still always win.
    var scenePlayMode: ScenePlayMode = .sceneFirst
    var paceDelay: Duration = .milliseconds(600)
    /// `paceDelay` as seconds — a slider-friendly bridge for the settings panel.
    var paceSeconds: Double {
        get { Double(paceDelay.components.seconds) + Double(paceDelay.components.attoseconds) * 1e-18 }
        set { paceDelay = .seconds(max(0, newValue)) }
    }
    /// When true (default), each turn is synthesized + played in its assigned voice and the loop is paced by speech duration (a short breath between turns). When false, the loop is text-only with a reading-paced gap.
    var voicedPlayback: Bool = true
    /// One-shot disruption armed by "throw a grenade" — the next turn is told to break the consensus, then this clears.
    var pendingGrenade: Bool = false
    /// Director's Chair Boot: force this speaker next with an exit directive, then remove them from the cast after the turn lands.
    var pendingBoot: PendingBoot?
    /// Director's Chair Direct: force this speaker next with a custom instruction (steer prose, ban a phrase, etc.) at Strict sampling.
    var pendingDirective: PendingDirective?
    /// Sticky note for remaining speakers after a boot (cleared on next boot or new cast).
    var lastDepartureNote: String?
    /// Speakers removed by Boot — kept for Multi-Talk / History / Markdown export so their past lines keep their own name + voice instead of collapsing onto the user tag or Multi-Talk's default stock voice (alba).
    var departedSpeakers: [Persona] = []
    /// Effective context ceiling for Compact % (loaded n_ctx when known).
    var modelContextLimitTokens: Int?
    /// Architecture max from LM Studio (`max_context_length`), when known. Shown when higher than the loaded limit so users know to raise n_ctx.
    var modelArchitectureMaxTokens: Int?
    /// Optional override for Compact denominator (tokens). `nil` = use server. Does not change LM Studio’s actual load — only our fill estimate.
    var contextLimitOverrideTokens: Int?
    /// Approximate model-facing fill 0…100 using the Qwen reference tokenizer.
    var contextFillPercent: Int?
    /// One-shot “near full” toast guard until Compact brings fill back down.
    var didWarnContextNearFull = false
    /// When true (and the user has a real character name), the director/conductor may pick the human as next speaker — parks the loop until they type/speak or the timeout fires.
    var includeUserInTurnOrder: Bool = false
    /// True while the loop is waiting on an invited user turn (not barge-in).
    var awaitingInvitedUserTurn: Bool = false
    /// Seconds the human has when tapped to speak.
    static let invitedUserTurnTimeoutSeconds: Double = 60
    /// Live countdown while `awaitingInvitedUserTurn` (drives composer banner).
    var invitedUserTurnSecondsRemaining: Int = 0
    /// Sentinel UUID for “human is next” in pick only — turns still use `speakerID == nil`.
    static let userTurnSpeakerID =
        UUID(uuidString: "A11CE5CE-0000-4000-8000-0000000005E2")!
    var invitedUserContinuation: CheckedContinuation<Bool, Never>?
    var invitedUserTimeoutTask: Task<Void, Never>?
    var maxTurns: Int = 60
    /// Hard per-turn length ceiling (OpenAI `max_tokens`). Keeps replies short on top of the "one or two sentences" instruction + stop sequences. Note this caps reasoning tokens too — see `LocalLLMClient.retriesUncappedOnStarvedReasoning`.
    var maxResponseTokens: Int = 250
    /// Repetition penalty applied to every speaker turn (llama.cpp / LM Studio).
    var repeatPenalty: Double = 1.2

    // MARK: - Composer
    var draft: String = ""
    /// Unsent Solo-style image attachments for the next human turn.
    var pendingAttachments: [ChatImageAttachment] = []
    /// In-window preview for a composer or transcript thumbnail.
    var previewAttachment: ChatImageAttachment?
    /// Server-reported Vision for the current serving model (forced override OR'd in).
    var modelSupportsVision: Bool = false

    // MARK: - Connection (mirrors ChatViewModel)
    var connectionState: ConnectionState = .checking
    /// Models the endpoint reports (refreshed on the health check) — ground truth for validating the one app-level model preference in `resolvedModel`. The model is configured ONCE in App Settings; there's no per-cast override.
    var availableModels: [String] = []

    // MARK: - Dictation / barge-in (mirrors ChatViewModel)
    var dictation: DictationStatus = .idle
    let dictationController = DictationController()
    var dictationStartingDraft: String = ""
    var dictationCapturedText: String = ""

    // MARK: - Saved-cast tracking + reuse confirmation
    /// SwiftData id of the loaded cast — so post-creation voice/preset edits persist back to the right saved cast.
    var currentCastID: UUID?
    /// JSON thread currently backing this Ensemble session.
    var currentThreadID: UUID?
    var threadBrowser: ChatThreadBrowser?
    var threadSaveTask: Task<Void, Never>?
    /// In-flight sidebar theme request. Single-flight — see requestEnsembleThemeIfNeeded.
    var themeTask: Task<Void, Never>?
    /// Transient confirmation shown after an explicit "Reuse Last".
    var castLoadedNotice: String?
    private var noticeToken: UUID?

    // MARK: - Context window
    var verbatimWindow: Int = 16
    var rollingSummary: String = ""
    /// Turns [0..<summarizedUpTo] are folded into `rollingSummary`; the rest render verbatim. Advanced by the background summarizer.
    var summarizedUpTo: Int = 0
    var rollingSummaryEnabled: Bool = true

    // MARK: - Deps
    private let engine: any TTSEngineProtocol
    private let player: StreamingPlayer
    let appState: AppState
    let session: URLSession
    let runner: SpokenTurnRunner
    let personaReasoningEffort: @MainActor () -> String?

    // MARK: - Loop bookkeeping
    private var loopTask: Task<Void, Never>?
    var healthCheckTask: Task<Void, Never>?
    /// Serving model whose context metadata has already been requested, so the 1 s poll asks once per model instead of once per second on endpoints that publish no context length.
    var contextMetadataProbedModel: String?
    /// Round-robin seat order. Internal so cast import / roster edits can reset it.
    var shuffledOrder: [UUID] = []
    var orderCursor: Int = 0
    var producedThisRun: Int = 0
    private(set) var isLooping = false
    /// Set by the runner's onError; read after a turn to stop the loop and preserve the surfaced `.error` state instead of clobbering it.
    var lastTurnFailed = false
    /// Soft-cut the in-flight speaker (Boot / Direct armed mid-line): cancel the runner only — keep `loopTask` alive so the loop picks the forced speaker next. Hard loop cancel was racing `isLooping` and could kill the run.
    var pendingSoftCut = false
    /// One-shot guard so the surface auto-loads the last saved cast exactly once on first appear (and never clobbers an in-progress conversation later).
    var didAttemptAutoLoad = false
    /// Background rolling-summary task (one at a time). Internal so import can cancel it.
    var summaryTask: Task<Void, Never>?
    /// In-flight Compact fill estimate. Coalesced — a newer turn supersedes it.
    var contextFillTask: Task<Void, Never>?
    /// Hard ceiling on verbatim turns rendered — a safety net so a repeatedly failing summarizer can't grow context without bound (drops the oldest unsummarized turns past this).
    static let maxContextTurns = 40

    private static let fallbackURL = URL(string: "http://localhost:1234")!

    // MARK: - Init
    init(
        engine: any TTSEngineProtocol,
        player: StreamingPlayer,
        appState: AppState,
        session: URLSession = .llm,
        personaReasoningEffort: @escaping @MainActor () -> String? = { nil }
    ) {
        self.engine = engine
        self.player = player
        self.appState = appState
        self.session = session
        self.personaReasoningEffort = personaReasoningEffort
        self.runner = SpokenTurnRunner(
            engine: engine,
            player: player,
            makeClient: { [appState, session] in
                LLMChatClient.make(localBaseURL: URL(string: appState.currentEndpointBaseURL) ?? Self.fallbackURL, session: session,
                                   useClaude: PersonaProviderStore.load().usesClaudeForConversations)
            }
        )
        loadDefaultCastIfNeeded()
    }

    /// Cancel every long-lived task. Mirrors `ChatViewModel`. Without it the 1 s `healthCheckTask` started by `startHealthChecks()` polls the endpoint for the rest of the process.
    ///
    /// The player is deliberately NOT stopped here. `AppState` owns a single `StreamingPlayer` shared with Solo Chat and read-aloud, so stopping it on this deinit could cut audio a different owner started.
    isolated deinit {
        loopTask?.cancel()
        healthCheckTask?.cancel()
        summaryTask?.cancel()
        contextFillTask?.cancel()
        themeTask?.cancel()
        threadSaveTask?.cancel()
        invitedUserTimeoutTask?.cancel()
    }

    /// Where this Ensemble's model calls go: Claude when the user opted into Claude conversations, else the local endpoint (MAVS-52).
    func makeClient() -> LLMChatClient {
        LLMChatClient.make(localBaseURL: URL(string: appState.currentEndpointBaseURL) ?? Self.fallbackURL, session: session,
                           useClaude: PersonaProviderStore.load().usesClaudeForConversations)
    }

    /// The local endpoint only — for the LM Studio connection and metadata probe, which have no Claude equivalent.
    func makeLocalClient() -> LocalLLMClient {
        LocalLLMClient(baseURL: URL(string: appState.currentEndpointBaseURL) ?? Self.fallbackURL, session: session)
    }

    /// Context window reported for the Compact meter while Claude runs the conversation. Every model in the picker has a 1M-token window.
    static let claudeContextTokens = 1_000_000

    /// The model id to send: the user's pinned model, else the model the connection probe resolved (mirrors ChatViewModel.send()'s fallback so a default LM Studio setup with no pinned model still works instead of POSTing an empty model id).
    var resolvedModel: String {
        let provider = PersonaProviderStore.load()
        if provider.usesClaudeForConversations { return provider.conversationModel }
        // The app-level model preference is the single source of truth — but honour it only if the endpoint actually serves it (otherwise it's a stale name from before the loaded model was swapped). Fall back to the loaded model so the live turns track reality.
        let saved = appState.chatSettings.model
        if !availableModels.isEmpty {
            // Endpoint probed — it's ground truth: honour the saved preference only if it's actually served, else use the loaded model.
            if !saved.isEmpty, availableModels.contains(saved) { return saved }
            return availableModels.first ?? saved
        }
        // Not probed yet — best effort from the saved preference / last connection.
        if !saved.isEmpty { return saved }
        if case let .connected(model) = connectionState { return model }
        return ""
    }

    // MARK: - Derived
    var currentSpeakerName: String? {
        guard let id = currentSpeakerID else { return nil }
        return cast.first(where: { $0.id == id })?.name
    }

    var isRunning: Bool {
        switch runState {
        case .picking, .generating, .speaking: return true
        default: return false
        }
    }

    /// Parked mid-run in Step mode. `isRunning` is false here, but the next turn is one click away — so background work must still not take the model.
    var isAwaitingStep: Bool {
        if case .awaitingStep = runState { return true }
        return false
    }

    var canRun: Bool {
        if case .connected = connectionState { return !cast.isEmpty }
        return false
    }

    // MARK: - Run control

    func start() {
        guard canRun else { return }
        producedThisRun = 0
        advanceMode = .auto
        seedOrderIfNeeded()
        runLoopTask()
    }

    func resume() {
        guard canRun else { return }
        advanceMode = .auto
        runLoopTask()
    }

    /// Park after the current turn finishes.
    func pause() {
        advanceMode = .step
    }

    /// Run exactly one turn, then park at `.awaitingStep`.
    func stepOnce() {
        guard canRun else { return }
        advanceMode = .step
        seedOrderIfNeeded()
        runLoopTask()
    }

    func stop() {
        loopTask?.cancel()
        runner.cancel()
        cancelDictation()
        // Deliberate stop — don't imply a timeout with the "in time" notice.
        completeInvitedUserTurn(submitted: false, noticeOnSkip: false)
        runState = .idle
        currentSpeakerID = nil
    }

    /// Cut the loop, the in-flight turn and the player — barge-in. Here so `loopTask` stays private to this file.
    func interruptForBargeIn() {
        pendingSoftCut = false
        loopTask?.cancel()
        runner.cancel()
    }

    /// Cancel only the in-flight LLM/TTS turn (Boot / Direct soft-cut). Does **not** cancel `loopTask` — the loop picks the forced speaker next.
    func runnerCancelForSoftCut() {
        runner.cancel()
    }

    /// Resume in the current advance mode (auto rolls; step runs one turn then parks). Used after a barge-in turn settles.
    func resumeCast() {
        guard canRun else { runState = .idle; return }
        seedOrderIfNeeded()
        runLoopTask()
    }

    /// Kick a single turn if the loop is parked — used after arming a grenade.
    func kickIfParked() {
        if !isLooping, canRun { resumeCast() }
    }

    /// Tear down in-progress dictation and reset the mic, so Stop never leaves it capturing into `draft`.
    func cancelDictation() {
        resetDictationToIdle()
    }

    /// Stop the speech controller and force the mic UI to idle — `.unavailable` must not stick after an invited-turn or barge-in cycle.
    func resetDictationToIdle() {
        dictationController.cancel()
        dictationCapturedText = ""
        dictation = .idle
    }

    // MARK: - Loop

    private func runLoopTask() {
        // The local server generates one response at a time — never let the decorative sidebar-title request sit in front of a turn.
        cancelEnsembleThemeRequest()
        loopTask?.cancel()
        loopTask = Task { @MainActor [weak self] in await self?.runLoop() }
    }

    private func runLoop() async {
        isLooping = true
        defer { isLooping = false }

        var lastSpeaker = lastSpeakerIDForPick()
        while !Task.isCancelled && producedThisRun < maxTurns {
            let produced = await runOneTurn(lastSpeaker: lastSpeaker)
            if !produced || Task.isCancelled { break }
            lastSpeaker = lastSpeakerIDForPick()
            producedThisRun += 1
            refreshSummaryIfNeeded()
            refreshContextFillEstimate()
            if advanceMode == .step {
                runState = .awaitingStep
                return
            }
            // After a Boot, shorten but don't zero the breath, so reactions land soon without slamming the next call into a cold cancel.
            let afterBoot = turns.last?.isSceneBeat == true
            let gap: Duration = {
                if afterBoot {
                    return voicedPlayback ? .milliseconds(200) : .milliseconds(150)
                }
                return voicedPlayback
                    ? paceDelay
                    : Self.interTurnDelay(for: turns.last?.content ?? "")
            }()
            try? await Task.sleep(for: gap)
        }
        // Don't clobber a surfaced error — a failed turn stops the loop and keeps `.error` visible instead of resetting to `.idle`.
        if !Task.isCancelled {
            if case .error = runState {} else { runState = .idle }
        }
        requestEnsembleThemeIfNeeded()
    }

    /// Reading-paced gap between turns when there's no audio — ~2.5 words/sec, clamped to a readable range, so a human can follow text-only mode. Static and pure for unit testing.
    static func interTurnDelay(for text: String) -> Duration {
        let words = text.split { $0 == " " || $0 == "\n" || $0 == "\t" }.count
        let seconds = min(12.0, max(1.8, Double(words) / 2.5))
        return .seconds(seconds)
    }

    private func seedOrderIfNeeded() {
        let ids = cast.map(\.id)
        if shuffledOrder.isEmpty || Set(shuffledOrder) != Set(ids) {
            var generator = SystemRandomNumberGenerator()
            shuffledOrder = (rngMode == .shuffleOnce) ? ids.shuffled(using: &generator) : ids
            orderCursor = 0
        }
    }

    // MARK: - Notices

    /// Show a transient confirmation banner, auto-cleared after a few seconds.
    func showNotice(_ text: String) {
        castLoadedNotice = text
        let token = UUID()
        noticeToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.noticeToken == token else { return }
            self.castLoadedNotice = nil
        }
    }
}

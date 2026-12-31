//
//  EnsembleModels.swift
//  mimika-ai-voice-studio
//
//  Pure runtime value types for Ensemble Mode's turn loop + conductor. These are deliberately separate from the SwiftData @Model types in EnsembleDataModels.swift: the @Models are storage; these are the in-memory, Sendable shapes the loop, conductor, and POV renderer pass around. A saved `EnsemblePersona` is mapped to a runtime `Persona` when a cast is loaded.
//
//  All of these are `nonisolated` (matching BundledVoice / PCMFrame house style) so the nonisolated Conductor and the SpokenTurnRunner's @Sendable task closures can construct and read them without crossing the module's default MainActor isolation.

import Foundation

// MARK: - Persona
// One speaker as the turn loop sees it: identity, the voice to synthesize in, the system prompt that defines the character, the per-agent LLM temperature, and a turn-selection weight (talkativeness dial).

nonisolated struct Persona: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var name: String
    var voiceID: String
    var systemPrompt: String
    /// Retained for persistence back-compat; no longer drives sampling. The `samplingPreset` is the single source of LLM temperature/top-p/top-k.
    var temperature: Double
    var weight: Double
    /// User-facing sampling preset (Strict / Relaxed / Spirited / Butterfly Chaser) — governs the LLM temperature/top-p/top-k for this speaker.
    var samplingPreset: SamplingPreset

    init(
        id: UUID = UUID(),
        name: String,
        voiceID: String,
        systemPrompt: String,
        temperature: Double = 0.7,
        weight: Double = 1.0,
        samplingPreset: SamplingPreset = .relaxed
    ) {
        self.id = id
        self.name = name
        self.voiceID = voiceID
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.weight = weight
        self.samplingPreset = samplingPreset
    }
}

// MARK: - SamplingPreset
// Friendly per-speaker "how on-the-rails" dial that maps to real sampling params. Stored on EnsemblePersona as its rawValue; surfaced as a segmented picker in setup.

nonisolated enum SamplingPreset: String, CaseIterable, Codable, Sendable {
    case strict
    case relaxed
    case spirited
    case butterflyChaser

    var displayName: String {
        switch self {
        case .strict:          return "Strict"
        case .relaxed:         return "Relaxed"
        case .spirited:        return "Spirited"
        case .butterflyChaser: return "Butterfly Chaser"
        }
    }

    var temperature: Double {
        switch self {
        case .strict:          return 0.3
        case .relaxed:         return 0.7
        case .spirited:        return 0.9
        case .butterflyChaser: return 1.1
        }
    }

    var topP: Double {
        switch self {
        case .strict:          return 0.85
        case .relaxed:         return 0.95
        case .spirited:        return 0.97
        case .butterflyChaser: return 0.98
        }
    }

    var topK: Int {
        switch self {
        case .strict:          return 20
        case .relaxed:         return 40
        case .spirited:        return 60
        case .butterflyChaser: return 100
        }
    }
}

// MARK: - UserPeer
// The human participant, modeled as a peer (not the hub) so the loop renders their turns the same way it renders any other named speaker.

nonisolated struct UserPeer: Equatable, Codable, Sendable {
    /// Display name — the transcript speaker tag. Defaults to the second-person "You" (right for the UI; used by the transcript, export, and history).
    var name: String = "You"
    /// Model-facing name. MUST NOT be a pronoun: the model treats a speaker label as a proper noun, so "You" gets echoed back as address ("Your skepticism", "questions You may have"). Defaults to a neutral proper noun and mirrors `name` once the user sets a real one.
    var modelName: String = "Guest"
}

// MARK: - EnsembleTurn
// One entry in the canonical, app-side transcript — the source of truth for both POV rendering and audio export. `speakerID == nil` means the user.

nonisolated struct EnsembleTurn: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var speakerID: UUID?
    var speakerName: String
    var content: String
    /// True when this line was truncated by a barge-in (Phase 4). Renders a "[cut off]" marker so the cast can react to being interrupted.
    var wasCutOff: Bool
    /// How many sentences of `content` were actually spoken before any cut.
    var spokenSentences: Int
    /// The sampling preset active for the SPEAKER when this turn was generated. Captured per-turn (a snapshot, not live) so the transcript shows preset history when the user changes a speaker's preset mid-conversation. nil for user turns. Ensemble-only — never part of the Multi-Talk export.
    var samplingPreset: SamplingPreset?
    /// True when this turn was the one-shot grenade bombshell (next speaker after the user armed the flame). Ensemble-only UI marker — not exported.
    var wasGrenade: Bool
    /// True when this turn carried a Director's Chair **Direct** instruction. Ensemble-only UI marker — not exported.
    var wasDirected: Bool
    /// Session-only images the human attached to this user turn (same types as Solo Chat). Never part of Multi-Talk / History text export.
    var attachments: [ChatImageAttachment]

    /// Synthetic "Scene" beats (boot deaths, etc.) — not a cast member or the user. Lands in POV history as a public event the models actually read.
    static let sceneBeatSpeakerID = UUID(uuidString: "A11CE5CE-0000-4000-8000-00000000BEA7")!

    /// True for director/scene announcements injected into the transcript.
    var isSceneBeat: Bool { speakerID == Self.sceneBeatSpeakerID }

    init(
        id: UUID = UUID(),
        speakerID: UUID?,
        speakerName: String,
        content: String = "",
        wasCutOff: Bool = false,
        spokenSentences: Int = 0,
        samplingPreset: SamplingPreset? = nil,
        wasGrenade: Bool = false,
        wasDirected: Bool = false,
        attachments: [ChatImageAttachment] = []
    ) {
        self.id = id
        self.speakerID = speakerID
        self.speakerName = speakerName
        self.content = content
        self.wasCutOff = wasCutOff
        self.spokenSentences = spokenSentences
        self.samplingPreset = samplingPreset
        self.wasGrenade = wasGrenade
        self.wasDirected = wasDirected
        self.attachments = attachments
    }

    private enum CodingKeys: String, CodingKey {
        case id, speakerID, speakerName, content
        case wasCutOff, spokenSentences, samplingPreset
        case wasGrenade, wasDirected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        speakerID = try c.decodeIfPresent(UUID.self, forKey: .speakerID)
        speakerName = try c.decode(String.self, forKey: .speakerName)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        wasCutOff = try c.decodeIfPresent(Bool.self, forKey: .wasCutOff) ?? false
        spokenSentences = try c.decodeIfPresent(Int.self, forKey: .spokenSentences) ?? 0
        samplingPreset = try c.decodeIfPresent(SamplingPreset.self, forKey: .samplingPreset)
        wasGrenade = try c.decodeIfPresent(Bool.self, forKey: .wasGrenade) ?? false
        wasDirected = try c.decodeIfPresent(Bool.self, forKey: .wasDirected) ?? false
        attachments = []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(speakerID, forKey: .speakerID)
        try c.encode(speakerName, forKey: .speakerName)
        try c.encode(content, forKey: .content)
        try c.encode(wasCutOff, forKey: .wasCutOff)
        try c.encode(spokenSentences, forKey: .spokenSentences)
        try c.encodeIfPresent(samplingPreset, forKey: .samplingPreset)
        try c.encode(wasGrenade, forKey: .wasGrenade)
        try c.encode(wasDirected, forKey: .wasDirected)
    }

    /// Public scene announcement (boot / environmental event).
    static func sceneBeat(_ content: String) -> EnsembleTurn {
        EnsembleTurn(
            speakerID: sceneBeatSpeakerID,
            speakerName: "Scene",
            content: content
        )
    }
}

// MARK: - Loop state

/// The public face of the turn-loop state machine (idle -> pick -> generate -> speak -> append -> loop), plus the user-turn and step-gate states.
nonisolated enum RunState: Equatable, Sendable {
    case idle
    case picking
    case generating(speaker: UUID)
    case speaking(speaker: UUID, sentenceIndex: Int)
    case awaitingStep        // .step mode, parked between turns
    case userTurn            // barge-in capture in progress
    case error(String)
}

/// Whether the loop advances autonomously or one turn at a time.
nonisolated enum AdvanceMode: Sendable {
    case auto
    case step
}

/// How the scramble dial behaves: re-draw the order every turn (chaos) or shuffle once at run start (stable-but-scrambled rotation).
nonisolated enum RNGMode: String, CaseIterable, Codable, Sendable {
    case rerollPerTurn
    case shuffleOnce
}

// MARK: - ScenePlayMode
// How hard the cast should stick to the user-set scene + mood vs. follow whatever heat the table (and the human) just introduced. Scene-first is the default for faithful scene play; Free is opt-in for off-rails chaos.

// MARK: - PendingBoot
// Director's Chair: one-shot exit directive for a cast member, then remove.

/// Armed boot: force this speaker next, inject exit framing, remove after turn.
nonisolated struct PendingBoot: Equatable, Sendable {
    let speakerID: UUID
    let reason: String
}

// MARK: - PendingDirective
// Director's Chair: one-shot cast-specific direction (steer / stop phrase / etc.).

/// Armed direction: force this speaker next, inject instruction, Strict sampling.
nonisolated struct PendingDirective: Equatable, Sendable {
    let speakerID: UUID
    let instruction: String
}

/// Whether Ensemble framing prioritizes free riffing or faithful scene play.
nonisolated enum ScenePlayMode: String, CaseIterable, Codable, Sendable {
    /// Light scene/mood hints; chase lively reactions and user digressions.
    case free
    /// Prefer advancing the established scene; still always honor the human.
    case sceneFirst

    var displayName: String {
        switch self {
        case .free:       return "Free"
        case .sceneFirst: return "Scene-first"
        }
    }
}

// MARK: - ChatSubMode
// The Chat tab's Solo (1:1) vs Ensemble (multi-agent) toggle. Persisted on AppState; defaults to .solo so existing behavior is unchanged on launch.

nonisolated enum ChatSubMode: String, CaseIterable, Sendable {
    case solo
    case ensemble
}

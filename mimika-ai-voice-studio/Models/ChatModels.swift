//
//  ChatModels.swift
//  mimika-ai-voice-studio
//
//  Phase 4 — chat data structures.

import Foundation

// MARK: - Role

nonisolated enum Role: String, Codable, Sendable {
    case user
    case assistant
    case system
}

// MARK: - ChatMessage

nonisolated struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var role: Role
    var content: String
    /// Session-only image attachments. Custom Codable intentionally omits these bytes so no existing persistence/export path can write them.
    var attachments: [ChatImageAttachment]
    /// HTTP acceptance state for user turns containing attachments.
    var deliveryState: ChatDeliveryState?
    /// Sentences already piped to the TTS pipeline. Used by the ChatViewModel to track how far auto-speak has advanced on a growing assistant message so it doesn't re-synthesize earlier sentences if the model retries.
    var spokenSentences: Int

    init(
        id: UUID = UUID(),
        role: Role,
        content: String = "",
        attachments: [ChatImageAttachment] = [],
        deliveryState: ChatDeliveryState? = nil,
        spokenSentences: Int = 0
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.attachments = attachments
        self.deliveryState = deliveryState
        self.spokenSentences = spokenSentences
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case role
        case content
        case spokenSentences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        spokenSentences = try container.decodeIfPresent(Int.self, forKey: .spokenSentences) ?? 0
        attachments = []
        deliveryState = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encode(spokenSentences, forKey: .spokenSentences)
    }
}

// MARK: - ViewMode

enum ViewMode: String, Sendable {
    case transcript
    case orb
}

// MARK: - TTS Backend

enum TTSBackendType: String, Codable, Sendable, CaseIterable, Identifiable {
    case pocketTTS = "pocket-tts"
    case fishSpeech = "fish-speech"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pocketTTS:  return "Pocket TTS (100M, CPU)"
        case .fishSpeech: return "Fish Audio S2 Pro (5B, MLX)"
        }
    }
}

nonisolated struct FishGenParams: Codable, Equatable, Sendable {
    var temperature: Float = 0.7
    var topP: Float = 0.7
    var topK: Int = 30

    static let `default` = FishGenParams()
}

// MARK: - Chat inference settings

/// Per-system-prompt sampling values captured with each Solo Chat request.
nonisolated struct ChatInferenceSettings: Equatable, Sendable {
    var temperature: Double
    var topP: Double
    var topK: Int
    var repeatPenalty: Double
    var maxTokens: Int? = nil

    static let `default` = ChatInferenceSettings(
        temperature: 0.7,
        topP: 0.7,
        topK: 30,
        repeatPenalty: 1.1,
        maxTokens: nil
    )
}

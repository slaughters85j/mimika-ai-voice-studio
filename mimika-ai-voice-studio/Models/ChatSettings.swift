//
//  ChatSettings.swift
//  mimika-ai-voice-studio
//
//  The app settings value, its storage, and decoding that survives new fields.

import Foundation

// MARK: - ChatSettings

nonisolated struct ChatSettings: Codable, Equatable, Sendable {
    var baseURL: String
    var model: String
    var systemPrompt: String
    var ttsVoiceID: String
    var singleVoiceSystemPrompt: String
    var multiTalkSystemPrompt: String
    var activeBackend: TTSBackendType
    var fishParams: FishGenParams
    /// Read-Aloud / menu-bar feature (opt-in). When true, the app shows a menu-bar voice picker and arms the system "Read Selection Aloud" service.
    var readAloudEnabled: Bool
    /// Voice used by the menu-bar read-aloud + the Services handler.
    var readAloudVoiceID: String
    /// Keep mimika available in the menu bar at login (SMAppService).
    var launchAtLogin: Bool
    /// Force-supported model capabilities, keyed by normalized endpoint/model.
    var capabilityOverrides: [String: Int]
    /// Load the selected model at app launch instead of waiting for the user to ask. Launch rather than first use of the Chat tab, because the Multi-Talk and Single Voice AI Script Writers hit the same endpoint and would otherwise never trigger the warm-up. Off by default: a cold load pulls multiple gigabytes into RAM, which is the wrong thing to do unasked to someone who opened the app to synthesize speech.
    var autoLoadModelAtLaunch: Bool

    static let `default` = ChatSettings(
        baseURL: "http://localhost:1234",
        model: "",
        systemPrompt: "",
        ttsVoiceID: "cosette",
        singleVoiceSystemPrompt: defaultSingleVoicePrompt,
        multiTalkSystemPrompt: defaultMultiTalkPrompt,
        activeBackend: .pocketTTS,
        fishParams: .default,
        readAloudEnabled: false,
        readAloudVoiceID: "cosette",
        launchAtLogin: false,
        capabilityOverrides: [:],
        autoLoadModelAtLaunch: false
    )

    static let defaultSingleVoicePrompt = """
    You are a script writer for a text-to-speech system. Generate ONLY the spoken \
    text — no stage directions, no speaker tags, no markdown, no quotation marks, \
    no parentheticals. Write natural, conversational speech that sounds good when \
    read aloud. Keep punctuation minimal and natural. Do NOT include any formatting \
    or metadata. Avoid ellipses.
    """

    static let defaultMultiTalkPrompt = """
    You are a script writer for a multi-voice text-to-speech system. Format your \
    output EXACTLY like this:

    {Speaker 1} Their dialogue here.
    {Speaker 2} Their response here.

    Rules:
    - Use EXACTLY the tags {Speaker 1} through {Speaker N} where N is the speaker count
    - Each speaker turn must start with a speaker tag on its own line
    - Write natural conversational dialogue
    - No stage directions, no parentheticals, no markdown
    - No quotation marks around dialogue
    - Avoid ellipses (use commas or dashes for pauses instead)
    - You may include [Xs] pause markers between lines for dramatic pauses (e.g. [1.5s])
    """
}

// MARK: - SettingsStore
// Thin UserDefaults wrapper. Sync API — settings are tiny and infrequent.

nonisolated enum SettingsStore {
    private static let key = "com.slaughtersj.mimika-ai-voice-studio.chatSettings"

    /// Pre-rename storage key. Commit `99bab45` (shipped v1.5.3) renamed this key alone and left its neighbours — `chatSubMode`, `multiTalkTagDisplayMode`, `pocketTTSChunkBudget`, `whisperActiveModel` — on the old prefix, so a user updating from v1.5.2 or earlier silently lost their endpoint, model and all three hand-written system prompts. `load()` falls back to this key once and writes the result forward. It is never written to, and deliberately never removed outside a full reset.
    private static let legacyKey = "com.slaughtersj.pocket-tts-macos.chatSettings"

    /// Where settings actually live. Under XCTest this is a volatile scratch suite, never the user's real domain.
    ///
    /// Data-integrity interlock, matching `ChatThreadStore` and `VoiceManager`. The unit tests run inside the real app host, and six test classes call `resetToDefaults()` in both `setUp` and `tearDown` while others write fixture endpoints and models through `AppState.applyChatConfiguration`. Against `.standard` that destroys the user's real `ChatSettings` blob — which holds not just toggles but all three hand-written system prompts (chat, single-voice, Multi-Talk), the endpoint, model, TTS voice, backend, read-aloud settings and launch-at-login.
    ///
    /// `nonisolated(unsafe)` is honest here: `UserDefaults` is documented thread-safe, it is simply not annotated `Sendable`. Immutable after init.
    nonisolated(unsafe) private static let defaults: UserDefaults = {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil else {
            return .standard
        }
        let suite = "mimika.settings.testsandbox.\(ProcessInfo.processInfo.processIdentifier)"
        UserDefaults.standard.removePersistentDomain(forName: suite)  // PIDs recycle
        return UserDefaults(suiteName: suite) ?? .standard
    }()

    /// Reads the stored settings, falling back once to the pre-rename key and writing that blob forward.
    ///
    /// The current key is always tried first, so a user who re-entered their settings after the rename can never have them overwritten by the older orphaned blob.
    static func load() -> ChatSettings {
        if let current = decode(forKey: key) {
            return current
        }
        guard let migrated = decode(forKey: legacyKey) else { return .default }
        save(migrated)
        return migrated
    }

    /// Decodes one stored blob, returning nil when the key is absent or the payload is unreadable.
    private static func decode(forKey storageKey: String) -> ChatSettings? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(ChatSettings.self, from: data)
    }

    static func save(_ settings: ChatSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    /// Clears both keys, so a reset cannot be undone by the migration fallback on the next `load()`.
    static func resetToDefaults() {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: legacyKey)
    }
}

// MARK: - ChatSettings migration-safe decoding
// Synthesized Codable throws on a missing key, so adding a field would make every existing saved settings blob fail to decode and silently reset to defaults. This tolerant decoder defaults any absent field to `.default`, so new fields (read-aloud, login item, …) can be added without losing prior settings. `encode(to:)` + `CodingKeys` stay synthesized.

extension ChatSettings {
    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChatSettings.default
        self.baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? d.baseURL
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        self.systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? d.systemPrompt
        self.ttsVoiceID = try c.decodeIfPresent(String.self, forKey: .ttsVoiceID) ?? d.ttsVoiceID
        self.singleVoiceSystemPrompt = try c.decodeIfPresent(String.self, forKey: .singleVoiceSystemPrompt) ?? d.singleVoiceSystemPrompt
        self.multiTalkSystemPrompt = try c.decodeIfPresent(String.self, forKey: .multiTalkSystemPrompt) ?? d.multiTalkSystemPrompt
        self.activeBackend = try c.decodeIfPresent(TTSBackendType.self, forKey: .activeBackend) ?? d.activeBackend
        self.fishParams = try c.decodeIfPresent(FishGenParams.self, forKey: .fishParams) ?? d.fishParams
        self.readAloudEnabled = try c.decodeIfPresent(Bool.self, forKey: .readAloudEnabled) ?? d.readAloudEnabled
        self.readAloudVoiceID = try c.decodeIfPresent(String.self, forKey: .readAloudVoiceID) ?? d.readAloudVoiceID
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        self.capabilityOverrides = try c.decodeIfPresent([String: Int].self, forKey: .capabilityOverrides) ?? d.capabilityOverrides
        self.autoLoadModelAtLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoLoadModelAtLaunch) ?? d.autoLoadModelAtLaunch
    }
}

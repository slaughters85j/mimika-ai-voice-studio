//
//  ContentView+Setup.swift
//  mimika-ai-voice-studio
//
//  First launch data migration and view model creation.

import SwiftData
import SwiftUI

extension ContentView {

    // MARK: - First-launch migration

    /// Seed `LocalLLMEndpoint` from the user's existing `chatSettings.baseURL`, and seed one `SystemPrompt` per scope from the matching `chatSettings.*SystemPrompt` value (falling back to the hardcoded defaults if blank).
    ///
    /// Both halves are idempotent — once a row exists for the endpoint or for a scope, subsequent calls leave existing data alone. Safe to call on every `onAppear`.
    func migrateChatSettingsIntoSwiftDataIfNeeded() {
        _ = AppDataStore.loadOrSeedEndpoint(
            modelContext,
            fallbackBaseURL: appState.chatSettings.baseURL
        )

        // Per-scope seed content: prefer the user's current value; fall back to the hardcoded scope default when blank so the user has something to edit instead of an empty editor.
        let chatBody = appState.chatSettings.systemPrompt
        let singleBody = appState.chatSettings.singleVoiceSystemPrompt.isEmpty
            ? ChatSettings.defaultSingleVoicePrompt
            : appState.chatSettings.singleVoiceSystemPrompt
        let multiBody = appState.chatSettings.multiTalkSystemPrompt.isEmpty
            ? ChatSettings.defaultMultiTalkPrompt
            : appState.chatSettings.multiTalkSystemPrompt

        AppDataStore.loadOrSeedPrompts(
            modelContext,
            seedContent: [
                .chat:        chatBody,
                .singleVoice: singleBody,
                .multiTalk:   multiBody,
                .ensemble:    PersonaWriterPrompts.expansionSystemDefault,
            ]
        )
    }

    // MARK: - VM bootstrap

    func spinUpViewModels() {
        guard let engine = appState.engine, let player = appState.player else { return }
        if singleVM == nil { singleVM = SingleVoiceViewModel(engine: engine, player: player, appState: appState) }
        if multiVM == nil  { multiVM  = MultiTalkViewModel(engine: engine, player: player, appState: appState) }

        // If the persisted backend is Fish, bootstrap it and swap engines.
        if appState.chatSettings.activeBackend == .fishSpeech {
            singleVM?.selectedVoiceID = "fish-default"
            // Cold start lands the default speaker cards on Pocket IDs; reconcile so the Fish pickers don't render blank. (The tag-protection fallback self-gates on the script actually containing tags, so an empty cold-start script is safe.)
            multiVM?.syncToBackend(.fishSpeech)
            Task {
                await appState.bootstrapFishIfNeeded()
                let active = appState.activeEngine
                singleVM?.setEngine(active)
                multiVM?.setEngine(active)
                print("[Backend] cold start — restored Fish engine")
            }
        }
        if chatVM == nil {
            chatVM = ChatViewModel(engine: engine, player: player, settings: appState.chatSettings, appState: appState)
        }
        if ensembleVM == nil {
            // Depends on the protocol-typed active engine (Phase 4 backend-decision):
            // Phase 1 is text-only so the engine is unused until Phase 3 wires synth.
            let chatViewModel = chatVM
            ensembleVM = EnsembleViewModel(
                engine: appState.activeEngine,
                player: player,
                appState: appState,
                personaReasoningEffort: { [weak chatViewModel] in
                    chatViewModel?.reasoningEffortForRequest
                }
            )
        }
        // BundledVoice catalog: discovered by VoiceLoader at engine init; map IDs → BundledVoice.
        let ids = engine.availableVoiceIDs()
        voices = ids.map { id in
            let type = BundledVoice.voiceType(forID: id)
            return type == .predefined ? BundledVoice(predefined: id) : BundledVoice(custom: id)
        }
    }
}

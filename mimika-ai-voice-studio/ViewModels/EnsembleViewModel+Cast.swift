//
//  EnsembleViewModel+Cast.swift
//  mimika-ai-voice-studio
//
//  Where the cast comes from. The demo cast, a cast from the persona writer, a saved cast, and live edits to the speakers.

import Foundation
import SwiftData

extension EnsembleViewModel {

    // MARK: - Default cast (Phase 1 hardcoded)

    func loadDefaultCastIfNeeded() {
        guard cast.isEmpty else { return }
        cast = Self.demoCast
    }

    static let demoCast: [Persona] = [
        Persona(
            name: "Ada",
            voiceID: "cosette",
            systemPrompt: "You are Ada, a sharp, dry systems engineer in a group conversation. Speak ONLY in spoken dialogue — no stage directions, no asterisks, no brackets. Keep replies to one or two sentences. You find most ideas naive but respect rigor. If someone calls you an AI, brush it off and carry on.",
            temperature: 0.7,
            samplingPreset: .relaxed
        ),
        Persona(
            name: "Bertrand",
            voiceID: "jean",
            systemPrompt: "You are Bertrand, a grandiose, over-confident futurist in a group conversation. Speak ONLY in spoken dialogue — no stage directions, no asterisks, no brackets. Keep replies to one or two sentences. You think every idea is world-changing. If someone calls you an AI, scoff and continue.",
            temperature: 0.9,
            samplingPreset: .spirited
        ),
    ]

    /// Replace the cast with a persona-writer result: resets the conversation, loads the runtime personas the loop uses, and persists the cast to SwiftData. Called from the setup flow once voices are confirmed.
    ///
    /// The thread file is deliberately NOT minted here. `detachAfterFlushingCurrentThread()` closes the previous thread, and `noteEnsembleThreadActivity()` opens a new one on the first turn — matching Solo's lazy creation, so a cast the user builds and abandons leaves no empty thread behind.
    func applyGeneratedCast(scene: String, mood: String, userName: String, confirmed: [ConfirmedPersona]) {
        guard !confirmed.isEmpty else { return }
        stop()
        detachAfterFlushingCurrentThread()
        self.scene = scene
        self.mood = mood
        let trimmedName = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        userPeer.name = trimmedName.isEmpty ? "You" : trimmedName
        userPeer.modelName = trimmedName.isEmpty ? "Guest" : trimmedName
        seedUserCharacterRosterFromActivePeer()
        turns = []
        rollingSummary = ""
        summarizedUpTo = 0
        summaryTask?.cancel(); summaryTask = nil
        shuffledOrder = []
        orderCursor = 0
        producedThisRun = 0
        cast = confirmed.map { entry in
            Persona(
                name: entry.full.name,
                voiceID: entry.voiceID,
                systemPrompt: entry.full.personaPrompt,
                temperature: entry.full.temperature,
                samplingPreset: entry.preset
            )
        }
        pendingBoot = nil
        pendingDirective = nil
        lastDepartureNote = nil
        departedSpeakers = []
        persistCast(scene: scene, mood: mood, confirmed: confirmed)
    }

    private func persistCast(scene: String, mood: String, confirmed: [ConfirmedPersona]) {
        guard let ctx = appState.modelContext else { return }
        let name = scene.isEmpty ? "Ensemble" : scene
        let castModel = EnsembleStore.create(ctx, name: name, scene: scene, mood: mood)
        castModel.userPeerName = userPeer.name
        currentCastID = castModel.id
        for (i, entry) in confirmed.enumerated() {
            EnsembleStore.addPersona(
                ctx, to: castModel,
                name: entry.full.name,
                voiceID: entry.voiceID,
                suggestedVoice: entry.full.voice,
                personaPrompt: entry.full.personaPrompt,
                temperature: entry.full.temperature,
                samplingPreset: entry.preset,
                readsOnOthers: entry.full.readsOnOthers,
                sortOrder: i
            )
        }
    }

    // MARK: - Reuse saved cast

    /// True when there's a saved cast to reuse (drives "Reuse Last"). A light fetch; casts are few.
    var hasSavedCast: Bool {
        guard let ctx = appState.modelContext else { return false }
        return !EnsembleStore.casts(ctx).isEmpty
    }

    /// Reuse the most-recently-saved cast — same speakers, voices, presets, scene, mood and model, no persona-writer round-trip. Resets the conversation like a fresh cast. False if nothing is saved.
    @discardableResult
    func loadLastCast() -> Bool {
        guard let ctx = appState.modelContext,
              let saved = EnsembleStore.casts(ctx).first else { return false }
        stop()
        currentCastID = saved.id
        scene = saved.scene
        mood = saved.mood
        // Restore the human peer's identity, or export's name-matched voice lookup hunts for "You" and never fires after a relaunch. The "You" default is skipped so modelName keeps its neutral "Guest".
        if !saved.userPeerName.isEmpty, saved.userPeerName != "You" {
            userPeer.name = saved.userPeerName
            userPeer.modelName = saved.userPeerName
        }
        seedUserCharacterRosterFromActivePeer()
        turns = []
        rollingSummary = ""
        summarizedUpTo = 0
        summaryTask?.cancel(); summaryTask = nil
        shuffledOrder = []
        orderCursor = 0
        producedThisRun = 0
        pendingBoot = nil
        pendingDirective = nil
        lastDepartureNote = nil
        departedSpeakers = []
        cast = saved.sortedPersonas.map { p in
            Persona(
                name: p.name,
                voiceID: p.voiceID,
                systemPrompt: p.personaPrompt,
                temperature: p.temperature,
                samplingPreset: p.samplingPreset
            )
        }
        return true
    }

    /// Reuse the last / selected-thread cast and confirm the members + scene. Always opens a *new* thread so the source is frozen.
    func reuseLastCast() {
        // Flush BEFORE the snapshot clears `turns`, or the source thread is saved empty.
        threadSaveTask?.cancel()
        flushEnsembleThreadSave()
        let snapshot = selectedThreadCastSnapshot()
        if let snapshot {
            applyCastSnapshot(snapshot, resetTurns: true)
        } else if !loadLastCast() {
            return
        }
        // Detach only — the new thread is minted on the first turn, so reusing a cast and walking away leaves nothing behind.
        currentThreadID = nil
        announceCastLoaded()
    }

    /// Show a transient "loaded" confirmation listing the cast + scene.
    private func announceCastLoaded() {
        let names = cast.map(\.name).joined(separator: ", ")
        let sceneBit = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        var line = names.isEmpty ? "Last cast loaded." : "Last cast loaded — \(names)"
        if !sceneBit.isEmpty {
            line += " · \(sceneBit)"
        }
        showNotice(line)
    }

    /// On first appear, replace the untouched demo cast with the most recent saved cast. Runs once; never disturbs an in-progress conversation.
    func autoLoadLastCastIfFresh() {
        guard !didAttemptAutoLoad else { return }
        didAttemptAutoLoad = true
        guard turns.isEmpty else { return }
        _ = loadLastCast()
    }

    // MARK: - Edit cast (post-creation)

    /// Change a speaker's voice live + persist it to the saved cast.
    func updatePersonaVoice(at index: Int, voiceID: String) {
        guard cast.indices.contains(index) else { return }
        cast[index].voiceID = voiceID
        persistPersonaEdit(at: index)
    }

    /// Change a speaker's sampling preset live + persist it to the saved cast.
    func updatePersonaPreset(at index: Int, preset: SamplingPreset) {
        guard cast.indices.contains(index) else { return }
        cast[index].samplingPreset = preset
        persistPersonaEdit(at: index)
    }

    // setPersonaName / setPersonaPrompt / commitPersonaEdit live in EnsembleViewModel+PersonaEdit.swift.

    // Internal, not private: the persona-edit sibling file's `commitPersonaEdit` funnels into it.
    func persistPersonaEdit(at index: Int) {
        guard let ctx = appState.modelContext, let saved = currentSavedCast(ctx) else { return }
        let personas = saved.sortedPersonas
        guard personas.indices.contains(index) else { return }
        personas[index].voiceID = cast[index].voiceID
        personas[index].samplingPreset = cast[index].samplingPreset
        personas[index].name = cast[index].name
        personas[index].personaPrompt = cast[index].systemPrompt
        EnsembleStore.update(ctx, cast: saved)
    }

    /// Prefer the loaded cast by id; fall back to most-recently-updated. Internal so Cast IO / roster extensions can persist membership changes.
    func currentSavedCast(_ ctx: ModelContext) -> EnsembleCast? {
        if let id = currentCastID,
           let match = EnsembleStore.casts(ctx).first(where: { $0.id == id }) { return match }
        return EnsembleStore.casts(ctx).first
    }
}

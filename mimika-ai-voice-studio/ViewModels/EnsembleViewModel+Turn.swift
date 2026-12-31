//
//  EnsembleViewModel+Turn.swift
//  mimika-ai-voice-studio
//
//  One spoken turn from start to finish. Pick the speaker, run the model and the voice, clean the text, and settle Boot and Direct.

import Foundation

extension EnsembleViewModel {

    // MARK: - One turn

    /// Internal, not private, so the loop can be exercised one turn at a time in unit tests. Returns whether the loop should continue.
    func runOneTurn(lastSpeaker: UUID?) async -> Bool {
        runState = .picking
        let pickCast = effectiveCastForTurnOrder()
        let excludeLast = lastSpeaker ?? lastSpeakerIDForPick()
        let nextID: UUID?
        // Boot / Direct force their target next so the instruction lands now. Boot wins if both are armed (exit is more urgent than a steer).
        if let boot = pendingBoot, cast.contains(where: { $0.id == boot.speakerID }) {
            nextID = boot.speakerID
        } else if let dir = pendingDirective, cast.contains(where: { $0.id == dir.speakerID }) {
            nextID = dir.speakerID
        } else if turnOrder == .director {
            nextID = await pickNextViaDirector(lastSpeaker: excludeLast, pickCast: pickCast)
        } else {
            var generator = SystemRandomNumberGenerator()
            nextID = Conductor.pickNext(
                cast: pickCast, turns: turns, lastSpeaker: excludeLast,
                mode: turnOrder, rng: rngMode,
                shuffledOrder: &shuffledOrder, cursor: &orderCursor, using: &generator
            )
        }

        // Director/conductor tapped the human peer.
        if nextID == Self.userTurnSpeakerID {
            _ = await waitForInvitedUserTurn()
            return !Task.isCancelled
        }

        guard let speakerID = nextID,
              let persona = cast.first(where: { $0.id == speakerID }) else {
            runState = .idle
            return false
        }
        await runTurn(persona: persona)
        if lastTurnFailed { return false }   // stop the loop; preserve `.error`
        return !Task.isCancelled
    }

    private func runTurn(persona: Persona) async {
        lastTurnFailed = false
        let grenade = pendingGrenade   // consume the one-shot disruption
        pendingGrenade = false
        let bootReason: String? = {
            guard let boot = pendingBoot, boot.speakerID == persona.id else { return nil }
            return boot.reason
        }()
        let direction: String? = {
            guard let dir = pendingDirective, dir.speakerID == persona.id else { return nil }
            return dir.instruction
        }()

        // Build the request BEFORE appending this turn's placeholder, so the persona sees only the context PRECEDING its own line — not an empty in-flight assistant turn plus a spurious "(continue)". Direct forces Strict sampling so the instruction is more likely obeyed.
        let directed = direction != nil
        let booting = bootReason != nil
        // Boot + Direct force Strict so the exit/steer is more likely obeyed.
        let preset: SamplingPreset = (directed || booting) ? .strict : persona.samplingPreset
        var messages = messagesForPersona(persona)
        // Local models skim long system prompts; put Boot / Direct notes on the last *user* message (merged so roles still alternate).
        if let direction, !direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Self.appendDirectorNote(to: &messages, personaName: persona.name, instruction: direction)
        }
        if booting {
            Self.appendBootNote(to: &messages, personaName: persona.name, reason: bootReason ?? "")
        }
        let request = SpokenTurnRunner.Request(
            messages: messages,
            model: resolvedModel,
            systemPrompt: framedSystemPrompt(
                persona, grenade: grenade, bootReason: bootReason, direction: direction
            ),
            temperature: preset.temperature,
            voiceID: persona.voiceID,
            options: currentSynthesisOptions(for: persona.voiceID),
            speak: voicedPlayback,   // Phase 3: synthesize + play in-voice
            collectSamples: false,   // Phase 6 flips this on for export
            stop: stopSequences(for: persona),
            maxTokens: maxResponseTokens,
            topP: preset.topP,
            topK: preset.topK,
            repeatPenalty: repeatPenalty,
            reasoningEffort: personaReasoningEffort()
        )

        let turnID = UUID()
        turns.append(EnsembleTurn(
            id: turnID,
            speakerID: persona.id,
            speakerName: persona.name,
            samplingPreset: preset,
            wasGrenade: grenade,
            wasDirected: directed
        ))
        currentSpeakerID = persona.id
        runState = .generating(speaker: persona.id)

        let result = await runner.run(
            request,
            stripBracketedTags: appState.chatSettings.activeBackend == .pocketTTS,
            onTextDelta: { [weak self] delta in self?.appendToTurn(id: turnID, delta: delta) },
            onSentence: { [weak self] index in
                self?.runState = .speaking(speaker: persona.id, sentenceIndex: index)
            },
            onSentencePlayed: { [weak self] index in
                guard let self, let i = self.turns.firstIndex(where: { $0.id == turnID }) else { return }
                self.turns[i].spokenSentences = index   // count of sentences fully HEARD
            },
            onError: { [weak self] error in
                // Soft-cut cancels the runner intentionally — not a fatal turn error.
                guard self?.pendingSoftCut != true else { return }
                self?.runState = .error(self?.shortError(error) ?? "error")
                self?.lastTurnFailed = true
            }
        )

        // Interrupted mid-turn (barge-in or Stop): the transcript was already finalized, so don't clobber it with the full generated text.
        if Task.isCancelled { return }

        // Soft-cut (Boot/Direct armed while someone else was mid-line): keep the loop running, truncate what was heard, leave Boot/Direct armed for the next pick. Do not finalize an incomplete exit here.
        if pendingSoftCut {
            pendingSoftCut = false
            applySoftCut(to: turnID)
            currentSpeakerID = nil
            lastTurnFailed = false
            return
        }

        // Clean multi-speaker leakage + a self-prefix, then store the result. Drop the turn if it ends up empty (garbage / no-output / errored).
        let cleaned = cleanedTurnText(result.text, speaker: persona)
        if cleaned.isEmpty {
            turns.removeAll { $0.id == turnID }
        } else if let i = turns.firstIndex(where: { $0.id == turnID }) {
            turns[i].content = cleaned
        }
        currentSpeakerID = nil
        if !cleaned.isEmpty {
            noteEnsembleThreadActivity()
        }

        // Boot: after a successful exit line, remove them and arm a note for the table. Failed/empty turns keep `pendingBoot` so the next pick retries.
        if bootReason != nil, !lastTurnFailed, !cleaned.isEmpty {
            finalizeBoot(of: persona, reason: bootReason ?? "")
        }
        // Direct: one-shot — clear only after a successful directed line.
        if direction != nil, !lastTurnFailed, !cleaned.isEmpty {
            pendingDirective = nil
        }
    }

    /// Truncate the in-flight turn after a soft runner cancel — heard sentences kept and marked cut-off, empty turns dropped. Same rules as barge-in truncate.
    private func applySoftCut(to turnID: UUID) {
        guard let idx = turns.firstIndex(where: { $0.id == turnID }) else { return }
        let turn = turns[idx]
        if voicedPlayback {
            if let kept = Self.truncatedSpokenText(
                content: turn.content, playedSentences: turn.spokenSentences
            ) {
                turns[idx].content = kept
                turns[idx].wasCutOff = true
            } else {
                turns.remove(at: idx)
            }
        } else if turn.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            turns.remove(at: idx)
        } else {
            turns[idx].wasCutOff = true
        }
    }

    /// Publish departure for remaining speakers and drop the booted persona.
    ///
    /// Models ignore a buried system note, so a **Scene** beat also goes into the shared history on the same channel as dialogue. That is what makes the table actually notice the departure.
    private func finalizeBoot(of persona: Persona, reason: String) {
        let reasonTrim = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = persona.name
        let beat: String
        if reasonTrim.isEmpty {
            beat = "\(name) is gone from the scene and cannot speak or be addressed again."
        } else {
            // Lead with the director reason so "a panel exploded and killed him" is what the cast reads in the transcript window.
            beat = "\(reasonTrim). \(name) is gone and cannot speak or be addressed again."
        }
        lastDepartureNote = beat
        pendingBoot = nil
        turns.append(.sceneBeat(beat))
        // Archive before remove so export can still map this speakerID → name/voice.
        if !departedSpeakers.contains(where: { $0.id == persona.id }) {
            departedSpeakers.append(persona)
        }
        _ = removeCastMember(id: persona.id)
        // Ensemble banner + app-wide toast (visible even with the Chair open).
        showNotice("Booted \(name)")
        presentBootToast("\(name) has been booted from the cast")
    }

    /// Surface a short app-level toast (ContentView banner) that auto-clears.
    private func presentBootToast(_ message: String) {
        appState.toastMessage = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if appState.toastMessage == message {
                appState.toastMessage = nil
            }
        }
    }

    // MARK: - Internals

    private func appendToTurn(id: UUID, delta: String) {
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[idx].content += delta
    }

    private func currentSynthesisOptions(for voiceID: String) -> SynthesisOptions {
        var options = SynthesisOptions()
        options.chunkTokenBudget = appState.pocketTTSChunkBudget
        options.seed = VoiceManager.shared.resolveSeedForSynthesis(voiceID: voiceID)
        return options
    }

    /// "Name:" stop sequences for every OTHER participant plus the user, so the server halts when the model switches speakers. Capped at 4, OpenAI's limit. The speaker's own name is excluded so a leading self-prefix falls to `cleanedTurnText`.
    private func stopSequences(for speaker: Persona) -> [String] {
        var names = cast.filter { $0.id != speaker.id }.map { $0.name }
        names.append(userPeer.modelName)
        let stops = names
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { "\($0):" }
        return Array(stops.prefix(4))
    }

    /// Strip a leading "<own name>:" self-prefix and truncate at the first other participant's "Name:" line that leaked past the stop sequences.
    func cleanedTurnText(_ raw: String, speaker: Persona) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownPrefix = "\(speaker.name):"
        if text.lowercased().hasPrefix(ownPrefix.lowercased()) {
            text = String(text.dropFirst(ownPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let others = cast.filter { $0.id != speaker.id }.map { $0.name } + [userPeer.modelName]
        var cut = text.endIndex
        for name in others where !name.trimmingCharacters(in: .whitespaces).isEmpty {
            if let range = text.range(of: "\(name):", options: [.caseInsensitive]) {
                cut = min(cut, range.lowerBound)
            }
        }
        return String(text[text.startIndex..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shortError(_ error: Error) -> String {
        let ns = error as NSError
        if error is URLError
            || ns.domain == NSURLErrorDomain
            || error is LocalLLMClient.ClientError {
            return LocalLLMClient.friendlyConnectionError(error)
        }
        let s = String(describing: error)
        if s.contains("Error Domain=") || s.contains("UserInfo=") {
            return LocalLLMClient.friendlyConnectionError(error)
        }
        return s.count > 80 ? String(s.prefix(80)) + "…" : s
    }
}

//
//  EnsembleViewModel+Prompt.swift
//  mimika-ai-voice-studio
//
//  The words sent to the model for each turn. Scene and mood framing plus the Boot, Direct and grenade notes.

import Foundation

extension EnsembleViewModel {

    // MARK: - Turn framing

    /// Frame each turn with the scene + mood. Persona prompts define WHO the cast are but nothing anchors WHAT they discuss, so an autonomous loop drifts off-theme and small models slide into meta "I am an AI" navel-gazing.
    ///
    /// `scenePlayMode` sets how hard that anchor pulls: Scene-first pushes faithful scene play, Free keeps a loose riff. The human always wins when they redirect.
    func framedSystemPrompt(
        _ persona: Persona,
        grenade: Bool = false,
        bootReason: String? = nil,
        direction: String? = nil
    ) -> String {
        let trimmedDirection = direction?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDirection = !(trimmedDirection?.isEmpty ?? true)
        let isBooting = bootReason != nil
        // Boot wins over Direct for lead-block priority (exit is absolute).
        let hasLeadProtocol = isBooting || hasDirection

        // Always-on: identity, "only your own single line" (stops the model scripting the whole table), no meta. Scene/mood added when set.
        var context = "You are \(persona.name). Respond ONLY as \(persona.name), with a single short line of spoken dialogue — just the words you say out loud, in the first person. Do NOT wrap your line in quotation marks. Do NOT narrate actions, gestures, tone, or expressions, and never describe yourself in the third person (no \"he said\", no \"she replies calmly\", no \"*sighs*\"). Do NOT write lines for any other character, and do NOT prefix your reply with a name. Remain fully in character; never refer to yourself as an AI, a model, or an assistant."
        // Introduce the human so the cast treats them as a participant, not scene text. Their turns arrive prefixed "<name>:", which a small model otherwise mistakes for an instruction addressed to itself.
        let you = userPeer.modelName   // model-facing label — never the "You" pronoun
        context += " \(you) is a real person in this conversation with you; their lines are prefixed \"\(you):\". When \(you) speaks or asks you something, acknowledge them and answer directly — never ignore them or just talk past them."

        let hasScene = !scene.isEmpty
        let hasMood = !mood.isEmpty
        switch scenePlayMode {
        case .free:
            if hasScene { context += " The scene: \(scene)." }
            if hasMood {
                context += " The mood and topic: \(mood). Stay roughly on topic, but always respond to \(you) when they speak."
            } else if hasScene {
                context += " Stay roughly in the scene, but always respond to \(you) when they speak."
            }
            context += " Free play is on: lively riffs, digressions, and wild turns are welcome — especially when \(you) steers that way."
        case .sceneFirst:
            if hasScene { context += " The scene: \(scene)." }
            if hasMood { context += " The mood and topic: \(mood)." }
            if hasLeadProtocol {
                // Soften scene-first so it cannot drown Boot / Direct.
                context += " SCENE PLAY (subordinate this turn): stay in character and in the world, but the DIRECTOR block above outranks continuing the prior thread if they conflict."
            } else {
                context += " SCENE-FIRST PLAY: your line should move this situation forward (an order, report, objection, reveal, or in-world action). Stay in character and in the world; avoid soft agreement loops and pure digressions that abandon the scene. Banter and heat are fine when they still serve the scene. CRITICAL: if \(you) deliberately redirects (a wild card, a new game, a personal beat), play *that* — never nanny or refuse \(you) back onto the original rails."
            }
            if !hasScene && !hasMood {
                context += " No scene/mood is set yet — keep the conversation coherent and in character until one is."
            }
        }

        // Sticky public fact after a boot. Also mirrored as a Scene transcript beat — this system line is a second hit for models that skim history.
        if let departure = lastDepartureNote, !departure.isEmpty {
            context += " CRITICAL SCENE EVENT (you witnessed this): \(departure) React in character if it affects you — shock, orders, grief, tactical fallout. Never address the departed or wait for their reply."
        }

        // If the user's line is most recent, make this turn a direct reply — unless Boot / Direct is active, which wins.
        if !hasLeadProtocol,
           turns.last?.speakerID == nil,
           let said = turns.last?.content.trimmingCharacters(in: .whitespacesAndNewlines),
           !said.isEmpty {
            context += " \(you) just said: \"\(said)\". Respond to that directly."
            if scenePlayMode == .sceneFirst {
                context += " Their move takes priority over the prior scene thread if they changed the game."
            }
        }
        if grenade {
            context += grenadeProtocolText(you: you)
        }

        // Boot / Direct lead the system prompt. Buried end-of-prompt notes were ignored under long persona framing.
        if isBooting {
            let head = Self.bootProtocolText(personaName: persona.name, reason: bootReason ?? "")
            return head + "\n\n" + persona.systemPrompt + "\n\n" + context
                + " REMINDER: this is your EXIT line — enact the BOOT at the top. One short spoken line, then you are gone forever."
        }
        if let d = trimmedDirection, !d.isEmpty {
            let head = Self.directProtocolText(personaName: persona.name, instruction: d)
            return head + "\n\n" + persona.systemPrompt + "\n\n" + context
                + " REMINDER: enact the DIRECTOR NOTE at the top — one short spoken line that does it. Do not ignore or half-comply."
        }
        return persona.systemPrompt + "\n\n" + context
    }

    /// Lead block for Director's Chair Boot — exit this line, then gone.
    static func bootProtocolText(personaName: String, reason: String) -> String {
        let r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        var body = """
        === BOOT — HIGHEST PRIORITY FOR THIS LINE ONLY ===
        You are \(personaName). A human director is REMOVING you from the scene NOW.
        This is your EXIT — your last line ever in this conversation.
        Enact the exit in character as one short spoken line (leave, die, be dismissed, storm out, collapse, etc.).
        Do NOT stay and continue the argument or the prior topic. Do NOT hedge. After this line you are gone forever.
        Do NOT mention the director, a "boot", or these brackets.
        """
        if !r.isEmpty {
            body += "\nHOW YOU EXIT (mandatory — make this audible in the dialogue): \(r)"
        }
        body += "\n=== END BOOT ==="
        return body
    }

    /// Append (or merge) the Boot exit cue into the last user message.
    static func appendBootNote(
        to messages: inout [ChatMessage],
        personaName: String,
        reason: String
    ) {
        let r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        var note = """
        [[BOOT — private for \(personaName) only; do not quote or mention this]]
        This is your EXIT from the scene — one short spoken line, then you are gone forever.
        Do NOT continue the prior argument.
        """
        if !r.isEmpty {
            note += "\nExit how: \(r)"
        }
        if let last = messages.indices.last, messages[last].role == .user {
            messages[last].content += "\n\n" + note
        } else {
            messages.append(ChatMessage(role: .user, content: note))
        }
    }

    /// Lead block for Director's Chair Direct — also mirrored into the last user message so models that skim system prompts still see the order.
    static func directProtocolText(personaName: String, instruction: String) -> String {
        let d = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        === DIRECTOR NOTE — HIGHEST PRIORITY FOR THIS LINE ONLY ===
        You are \(personaName). A human director has given you a private stage direction.
        You MUST enact it fully in your next spoken line while staying in character.
        If it conflicts with the prior topic, soft agreement, or scene-first drift, OBEY THE NOTE.
        Do NOT mention the director, a "note", "instructions", or these brackets.
        Do NOT merely acknowledge and continue the prior thread — CHANGE what you say so the note is audible in the dialogue.
        THE NOTE: \(d)
        === END DIRECTOR NOTE ===
        """
    }

    /// Append to, or merge into, the last user message so chat templates requiring strict user/assistant alternation still accept the request.
    static func appendDirectorNote(
        to messages: inout [ChatMessage],
        personaName: String,
        instruction: String
    ) {
        let d = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return }
        let note = """
        [[DIRECTOR NOTE — private for \(personaName) only; do not quote or mention this]]
        Highest priority for your next spoken line — enact this fully in character:
        "\(d)"
        One short line of dialogue that makes the note happen. Do not ignore it or only nod at the prior topic.
        """
        if let last = messages.indices.last, messages[last].role == .user {
            messages[last].content += "\n\n" + note
        } else {
            messages.append(ChatMessage(role: .user, content: note))
        }
    }

    /// One-shot disruption text. Scene-first keeps bombshells in-world unless the human already yanked the table off the rails.
    private func grenadeProtocolText(you: String) -> String {
        switch scenePlayMode {
        case .free:
            return " GRENADE PROTOCOL — MANDATORY FOR THIS LINE ONLY. The table has collapsed into polite groupthink and you are the chaos agent. You MUST violently derail the consensus: (1) reject the last shared conclusion as naive, dangerous, or boring; (2) introduce a concrete, unexpected bombshell — a secret, accusation, plot twist, inconvenient fact, or wildly reframed stakes that NOBODY has raised yet; (3) force at least one other person to defend themselves or pick a side. Do NOT hedge, do NOT say \"I somewhat disagree\", do NOT summarize common ground, do NOT continue the prior topic gently. One short spoken line, in character, that detonates the conversation and makes smooth agreement impossible."
        case .sceneFirst:
            return " GRENADE PROTOCOL — MANDATORY FOR THIS LINE ONLY. Detonate the stale consensus WITHOUT abandoning the established scene and stakes (unless \(you) already redirected elsewhere — then follow them). (1) Reject the last shared conclusion as naive, dangerous, or boring; (2) drop a concrete in-world bombshell — sabotage, betrayal, false sensor hit, secret order, hidden cost, or a hard tactical twist nobody raised yet; (3) force at least one other person to defend themselves or pick a side. Do NOT hedge or soft-agree. One short spoken line, in character, that detonates the conversation while still playing the scene."
        }
    }
}

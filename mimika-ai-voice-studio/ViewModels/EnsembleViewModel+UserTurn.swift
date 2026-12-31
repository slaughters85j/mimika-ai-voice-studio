//
//  EnsembleViewModel+UserTurn.swift
//  mimika-ai-voice-studio
//
//  The human's place in the table. Joining the turn order, sending a line, and the timed invitation to speak.

import Foundation
#if os(macOS)
import AppKit
#endif

extension EnsembleViewModel {

    // MARK: - Turn order membership

    /// True when Cast & Settings (or New Cast) set a proper character name.
    var hasRealUserCharacterName: Bool {
        let n = userPeer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !n.isEmpty && n != "You"
    }

    /// Toggle “include me in turn order”; requires a real character name.
    func setIncludeUserInTurnOrder(_ on: Bool) {
        if on, !hasRealUserCharacterName {
            includeUserInTurnOrder = false
            showNotice("Set your character name in Cast & Settings first")
            return
        }
        includeUserInTurnOrder = on
        shuffledOrder = []
        orderCursor = 0
    }

    /// Live cast plus optional synthetic user peer for Conductor / Director picks.
    func effectiveCastForTurnOrder() -> [Persona] {
        guard includeUserInTurnOrder, hasRealUserCharacterName else { return cast }
        var expanded = cast
        expanded.append(Persona(
            id: Self.userTurnSpeakerID,
            name: userPeer.modelName,
            voiceID: "",
            systemPrompt: ""
        ))
        return expanded
    }

    /// Last speaker id for pick exclusion — maps user turns (`speakerID == nil`) to the synthetic user-turn id when include-me is on.
    func lastSpeakerIDForPick() -> UUID? {
        guard let last = turns.last, !last.isSceneBeat else { return nil }
        if last.speakerID == nil {
            return includeUserInTurnOrder ? Self.userTurnSpeakerID : nil
        }
        return last.speakerID
    }

    // MARK: - Submitting a line

    /// Inject a user turn. The user is a peer: a running loop picks it up next iteration (mention override honored), otherwise we advance one turn so someone reacts.
    func submitUserTurn() {
        // Invited turn (director/conductor tapped the human) — complete the wait.
        if awaitingInvitedUserTurn {
            guard appendPendingUserTurn() else { return }
            // Always kill the mic session — leaving it running after Send stuck the button on .unavailable via late onError callbacks.
            resetDictationToIdle()
            completeInvitedUserTurn(submitted: true)
            return
        }
        // After a barge-in, submitting resumes the cast in the prior advance mode instead of queuing/stepping.
        if case .userTurn = runState { finishBargeIn(); return }
        guard appendPendingUserTurn() else { return }
        if !isLooping, canRun {
            stepOnce()
        }
    }

    /// Consume draft + pending images into a user `EnsembleTurn`. False when there is nothing to send, or Vision is missing for attached images.
    @discardableResult
    func appendPendingUserTurn() -> Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = pendingAttachments
        guard !text.isEmpty || !images.isEmpty else { return false }
        if !images.isEmpty, !supportsVision {
            showNotice("The current model does not support Vision. Remove the images or pick a Vision model.")
            return false
        }
        let encoded = turns.flatMap(\.attachments).reduce(0) { $0 + $1.encodedURLByteCount }
            + images.reduce(0) { $0 + $1.encodedURLByteCount }
        if encoded > ChatImageLimits.maxEncodedRequestBytes {
            showNotice("Image history exceeds the 64 MiB encoded request limit.")
            return false
        }
        draft = ""
        pendingAttachments = []
        turns.append(EnsembleTurn(
            id: UUID(),
            speakerID: nil,
            speakerName: userPeer.name,
            content: text,
            attachments: images
        ))
        noteEnsembleThreadActivity()
        return true
    }

    // MARK: - Invited user turn (include me in turn order)

    /// Park the loop until the user submits a line or the timeout elapses.
    func waitForInvitedUserTurn() async -> Bool {
        awaitingInvitedUserTurn = true
        invitedUserTurnSecondsRemaining = Int(Self.invitedUserTurnTimeoutSeconds)
        runState = .userTurn
        presentUserTurnToast()
        playUserTurnCue()

        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            invitedUserContinuation = cont
            invitedUserTimeoutTask?.cancel()
            invitedUserTimeoutTask = Task { @MainActor [weak self] in
                guard let self else { return }
                var left = Int(Self.invitedUserTurnTimeoutSeconds)
                self.invitedUserTurnSecondsRemaining = left
                while left > 0 {
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { return }
                    left -= 1
                    self.invitedUserTurnSecondsRemaining = left
                }
                self.completeInvitedUserTurn(submitted: false)
            }
        }
    }

    /// Forfeit an invited turn on purpose, without waiting out the countdown.
    ///
    /// The invite often lands just after the user has already typed a line, and the alternative is sitting through the full timeout.
    func skipInvitedUserTurn() {
        guard awaitingInvitedUserTurn else { return }
        // Suppress the timeout-flavored notice — this was deliberate, not a lapse.
        completeInvitedUserTurn(submitted: false, noticeOnSkip: false)
        showNotice("Turn skipped")
    }

    /// Resume a parked invited-user wait (submit or timeout).
    /// - Parameter noticeOnSkip: when false (Stop), skip the timeout-flavored notice.
    func completeInvitedUserTurn(submitted: Bool, noticeOnSkip: Bool = true) {
        invitedUserTimeoutTask?.cancel()
        invitedUserTimeoutTask = nil
        awaitingInvitedUserTurn = false
        invitedUserTurnSecondsRemaining = 0
        // Always re-arm the mic — invited turns leave dictation mid-session if the user hit Send while still listening.
        resetDictationToIdle()
        guard let cont = invitedUserContinuation else { return }
        invitedUserContinuation = nil
        cont.resume(returning: submitted)
        if !submitted, noticeOnSkip {
            showNotice("Skipped — no line from you in time")
        }
    }

    private func presentUserTurnToast() {
        let secs = Int(Self.invitedUserTurnTimeoutSeconds)
        let msg = "You're up, \(userPeer.modelName) — \(secs)s to speak or type"
        appState.toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if appState.toastMessage == msg {
                appState.toastMessage = nil
            }
        }
    }

    private func playUserTurnCue() {
        #if os(macOS)
        // Short system cue so the user notices without watching the UI.
        NSSound.beep()
        #endif
    }
}

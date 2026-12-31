//
//  EnsembleViewModel+Summary.swift
//  mimika-ai-voice-studio
//
//  Folds turns that left the verbatim window into the rolling summary.

import Foundation

extension EnsembleViewModel {

    // MARK: - Rolling summary (Phase 5 — context management)

    /// How many out-of-window turns accumulate before a fold runs.
    private static let summaryBatchSize = 8
    private static let summaryMaxTokens = 256

    /// Whether enough turns have fallen out of the verbatim window since the last fold to warrant another summary. Pure, for testing.
    static func shouldSummarize(turnCount: Int, verbatimWindow: Int, summarizedUpTo: Int, batch: Int) -> Bool {
        (turnCount - verbatimWindow) - summarizedUpTo >= batch
    }

    /// Fold newly out-of-window turns into the rolling summary in the background, one at a time and off the critical path, so long sessions stay within the context window.
    func refreshSummaryIfNeeded() {
        guard rollingSummaryEnabled, summaryTask == nil else { return }
        guard Self.shouldSummarize(turnCount: turns.count, verbatimWindow: verbatimWindow,
                                   summarizedUpTo: summarizedUpTo, batch: Self.summaryBatchSize) else { return }
        let target = turns.count - verbatimWindow
        let newTurns = Array(turnsForModel()[summarizedUpTo..<target])
        let prior = rollingSummary
        summaryTask = Task { [weak self] in
            guard let self else { return }
            let summary = await self.summarize(newTurns, prior: prior)
            // A reset (new/reused cast) cancels this task — never write a stale summary over the fresh conversation.
            if Task.isCancelled { return }
            // Advance only on a real summary; on empty, keep the turns in the window (bounded by maxContextTurns) and retry next turn.
            if !summary.isEmpty {
                self.rollingSummary = summary
                self.summarizedUpTo = target
            }
            self.summaryTask = nil
        }
    }

    /// Folds `newTurns` into `prior`, capped at `summaryMaxTokens` to stay short on a shared local runner. Returns "" on any failure so the caller does NOT advance `summarizedUpTo` — it retries next turn, and the window stays bounded by `maxContextTurns`. The reasoning channel is never requested: chain-of-thought is not a usable summary.
    private func summarize(_ newTurns: [EnsembleTurn], prior: String) async -> String {
        let lines = newTurns.map { "\($0.speakerName): \($0.content)" }.joined(separator: "\n")
        let system = "You maintain a running third-person summary of a group conversation, used as context. Keep it tight (3-6 sentences): who is involved, the key points and disagreements, and any unresolved threads. Output ONLY the summary."
        let user = prior.isEmpty
            ? "Summarize the conversation so far:\n\(lines)"
            : "Summary so far:\n\(prior)\n\nNew exchanges to fold in:\n\(lines)\n\nReturn one updated, combined summary."
        do {
            var raw = ""
            let stream = makeClient().streamChat(
                messages: [ChatMessage(role: .user, content: user)],
                model: resolvedModel, systemPrompt: system, temperature: 0.3,
                maxTokens: Self.summaryMaxTokens,
                reasoningEffort: LocalLLMClient.utilityReasoningEffort
            )
            for try await delta in stream { raw += delta }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return ""
        }
    }
}

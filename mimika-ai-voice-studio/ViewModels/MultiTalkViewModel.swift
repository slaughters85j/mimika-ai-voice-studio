//
//  MultiTalkViewModel.swift
//  mimika-ai-voice-studio
//
//  Drives the Multi-Talk tab. Owns the script, the speaker cards, and the tag and formatting edits. Synthesis and playback live in MultiTalkViewModel+Synthesis.swift.

import Foundation
import Observation
import SwiftData

// MARK: - SpeakerTagMode

/// How `{...}` tags should read in the script body. Toggled by the Multi-Talk view's tag-mode picker; transforms the script in place.
nonisolated enum SpeakerTagMode: String, CaseIterable, Identifiable, Sendable {
    /// `{Speaker 1}` — the speaker card's editable name. Default; matches the AI Writer's typical output format.
    case speakerLabel
    /// `{Beverly Crusher Normal}` — the assigned voice's display name. Easier to read on long multi-speaker scripts.
    case voiceName

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .speakerLabel: return "Speaker labels"
        case .voiceName:    return "Voice names"
        }
    }
}

@MainActor
@Observable
final class MultiTalkViewModel {

    // MARK: - Inputs
    var speakers: [MultiTalkSpeaker] = [
        MultiTalkSpeaker(name: "Speaker 1", voiceID: BundledVoice.default.id)
    ]
    var script: String = ""

    /// P1-N1: how per-speaker RMS targets combine across the script. `perVoice` lets each speaker keep its own configured target; `matchLoudest` / `matchQuietest` collapse everyone to a common target. Session-scoped (not persisted) — Electron's picker behaves the same way.
    var normalizationStrategy: MultiTalkNormalizationStrategy = .perVoice

    /// View-supplied closure that resolves a voiceID to its display name (e.g. `"cosette"` → `"Cosette"`, `"imported:<UUID>"` → `"Beverly Crusher Normal"`). Set by MultiTalkView on appear and consumed by `applyTagMode` and the synthesis parser. The view is the source of truth because voice catalogs live there (stock voices on the view's prop, saved voices on VoiceManager.shared).
    var voiceNameResolver: ((String) -> String?)?

    // MARK: - Outputs
    var status: SynthesisStatus = .idle {
        didSet {
            // A backend switch that arrived mid-synthesis parked itself here (mutating script/cards under a running parse desyncs display from audio) — apply it as soon as the run ends.
            if !status.isWorking, let backend = pendingBackendSync {
                pendingBackendSync = nil
                syncToBackend(backend)
            }
        }
    }

    /// Backend reconciliation deferred because a synthesis was running — see `syncToBackend` in MultiTalkViewModel+BackendSync.swift.
    var pendingBackendSync: TTSBackendType?
    var lastResultSamples: [Float]? = nil
    var lastError: String? = nil

    // MARK: - Deps
    private(set) var engine: any TTSEngineProtocol
    let player: StreamingPlayer
    /// Internal (not private): the +BackendSync file reads the persisted tag display mode through it, and the +Synthesis file reads the chunk budget.
    let appState: AppState
    private(set) var modelContext: ModelContext?
    var currentTask: Task<Void, Never>?

    /// Cursor-aware bridge into the script editor. Insert speaker tags and pause markers via this to land them at the caret. The view supplies the actual NSTextView via `MacTextEditor`'s coordinator.
    let editorBridge = TextEditorBridge()

    init(engine: any TTSEngineProtocol, player: StreamingPlayer, appState: AppState) {
        self.engine = engine
        self.player = player
        self.appState = appState

        // Default voice-name resolver — VM-owned so backend reconciliation works even before the Multi-Talk tab has ever appeared (the view used to install this in .onAppear, which left the resolver nil for backend switches made from other tabs). `engine` here is the Pocket engine at construction time, whose catalog names the stock voices; setEngine later swapping to Fish doesn't matter — stock IDs and names are static.
        let stockNames = Dictionary(uniqueKeysWithValues:
            engine.availableVoiceIDs().map { ($0, BundledVoice(predefined: $0).name) })
        self.voiceNameResolver = { voiceID in
            // Fish's built-in voice — matches the picker's label.
            if voiceID == "fish-default" { return "Default Voice" }
            if let stock = stockNames[voiceID] { return stock }
            if voiceID.hasPrefix("imported:") {
                return VoiceManager.shared.voice(for: String(voiceID.dropFirst("imported:".count)))?.name
            }
            // Fish saved-voice IDs are the RAW VoiceManager UUID.
            return VoiceManager.shared.voice(for: voiceID)?.name
        }
    }

    func setEngine(_ engine: any TTSEngineProtocol) {
        self.engine = engine
    }

    func setModelContext(_ ctx: ModelContext) { self.modelContext = ctx }

    func applyReuse(script: String, speakers refs: [SpeakerRef], normalizeSpeakers: Bool) {
        // Card names ARE the speaker identities. Two origins:
        //   * normalizeSpeakers == false (History reuse): the saved card names ("Alice", "Andy") restore VERBATIM — reuse gives back exactly the setup the user built, and re-synthesis saves the same names again.
        //   * normalizeSpeakers == true (Ensemble episodes, Solo-chat transcripts — sources without user-authored cards): cards arrive as generic "Speaker N" and tags canonicalize to match; the persona↔voice assignment carries the identity.
        //
        // Either way, tags are rewritten TO the card labels through the same canonicalizer: ref-name tags map to their card's label, and voice-name-form tags (a script saved in Voice-names mode) map via each ref's resolved PRE-remap voice name — so they land on a card instead of stranding after a cross-backend remap. Only names resolved by exactly one ref qualify. Tags matching nothing survive as-is.
        let labels: [String] = refs.enumerated().map { (i, ref) in
            let trimmed = ref.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return (normalizeSpeakers || trimmed.isEmpty) ? "Speaker \(i + 1)" : trimmed
        }
        var aliasCounts: [String: Int] = [:]
        for ref in refs {
            if let vn = voiceNameResolver?(ref.voiceID) { aliasCounts[vn, default: 0] += 1 }
        }
        var aliases: [String: Int] = [:]
        for (i, ref) in refs.enumerated() {
            if let vn = voiceNameResolver?(ref.voiceID), aliasCounts[vn] == 1 { aliases[vn] = i }
        }
        self.script = Self.canonicalizedScript(script, refs: refs, voiceNameAliases: aliases, labels: labels)
        self.speakers = zip(labels, refs).map { label, ref in
            MultiTalkSpeaker(name: label, voiceID: ref.voiceID)
        }
        if self.speakers.isEmpty {
            self.speakers = [MultiTalkSpeaker(name: "Speaker 1", voiceID: BundledVoice.default.id)]
        }
        // Land on the active backend's voice-ID scheme (an Ensemble export carries Pocket IDs even when Fish is active), then put the tags in the form the Script Display toggle promises.
        remapSpeakerVoices(to: appState.chatSettings.activeBackend)
        syncScriptTagsToDisplayMode()
    }

    // MARK: - Speaker editing
    func addSpeaker() {
        let n = speakers.count + 1
        // Backend-aware default: a Pocket stock ID under Fish would render the new card's picker as "Unavailable Voice" and silently synthesize with a different voice than shown.
        let vid = appState.chatSettings.activeBackend == .fishSpeech
            ? "fish-default"
            : BundledVoice.default.id
        speakers.append(MultiTalkSpeaker(name: "Speaker \(n)", voiceID: vid))
    }

    func removeSpeaker(at idx: Int) {
        guard speakers.count > 1, speakers.indices.contains(idx) else { return }
        speakers.remove(at: idx)
    }

    func insertSpeakerTag(_ name: String) {
        // Speaker tags land on a fresh line by convention. The bridge inserts at the caret (or replaces the current selection); we still prepend a newline if the caret isn't already at start-of-line.
        let snippet = "\n{\(name)} "
        editorBridge.insertAtCursor(snippet) { [weak self] s in self?.script.append(s) }
    }

    func insertPause(seconds: Double) {
        // Inline at the caret — the user wants `[1.5s]` where they were typing, not appended to the end of the buffer.
        let snippet = "[\(String(format: "%.1f", seconds))s]"
        editorBridge.insertAtCursor(snippet) { [weak self] s in self?.script.append(s) }
    }

    // MARK: - Tag display mode

    /// Rewrite all `{...}` tags in the script to match the requested mode. Caller supplies `voiceNameLookup` because the view layer is the source of truth for stock + saved voice names.
    ///
    /// For each tag in the script:
    ///   * Look up which speaker it belongs to (by current name OR by resolved voice name — handles mid-flight scripts where the user has been mixing forms).
    ///   * Rewrite using the matched speaker's `.speakerLabel` or `.voiceName` representation per `newMode`.
    ///
    /// Tags whose name matches no speaker (e.g. AI-generated names the user hasn't created cards for) are left unchanged.
    func applyTagMode(_ newMode: SpeakerTagMode) {
        // (The mode itself lives on AppState — the picker's binding already wrote it. This function's job is just the script rewrite that should happen as a side effect of the toggle.)

        // Build forward dictionaries: any recognized form of each speaker → that speaker.
        var byAnyName: [String: MultiTalkSpeaker] = [:]
        for s in speakers {
            byAnyName[s.name] = s
            if let vn = voiceNameResolver?(s.voiceID) {
                byAnyName[vn] = s
            }
        }

        // Rewriting a tag INTO a shared (or blank) name is irreversible — two speakers' tags become one and can never be told apart again. Both directions therefore only rewrite via names carried by exactly ONE speaker (helpers in MultiTalkViewModel+BackendSync); everything else keeps its current tag form until fixed.
        let uniqueVoiceNames = uniquelyResolvedVoiceNames()
        let uniqueLabels = uniqueSpeakerLabels()

        let pattern = #"\{([^{}]+)\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = script as NSString
        let matches = regex.matches(in: script, range: NSRange(location: 0, length: ns.length))

        // Walk back to front so range edits don't invalidate earlier ranges.
        var result = script
        for match in matches.reversed() {
            let nameRange = match.range(at: 1)
            let name = ns.substring(with: nameRange).trimmingCharacters(in: .whitespaces)
            guard let speaker = byAnyName[name] else { continue }
            let replacement: String
            switch newMode {
            case .speakerLabel:
                let label = speaker.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard uniqueLabels.contains(label) else { continue }
                replacement = label
            case .voiceName:
                guard let vn = voiceNameResolver?(speaker.voiceID),
                      uniqueVoiceNames.contains(vn) else { continue }
                replacement = vn
            }
            if replacement == name { continue }   // already in the right form
            let nsResult = result as NSString
            // Translate the original match's nameRange to the same logical position in `result` — they're equal until we mutate, and we're walking back-to-front, so the range is still valid against `result` here.
            result = nsResult.replacingCharacters(in: nameRange, with: replacement)
        }
        if result != script { script = result }
    }

    /// Rewrite every `{oldName}` tag in the script body to `{newName}`. Called from `MultiTalkView`'s `.onChange(of: viewModel.speakers)` when a card's name field changes, so existing tags stay in sync. No-op when `oldName == newName`, when either is whitespace-only, or when the script has no matching tags (e.g. user is in voice-name mode where tags don't use the card's label).
    func renameSpeakerTags(from oldName: String, to newName: String) {
        let oldTrimmed = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTrimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldTrimmed.isEmpty, !newTrimmed.isEmpty, oldTrimmed != newTrimmed else { return }

        // Delegates to the shared escaped-regex tag rewriter in MultiTalkViewModel+BackendSync.swift (`oldName` is user input, so metachars must be escaped — replaceTags handles both sides).
        let result = Self.replaceTags(in: script, name: oldTrimmed, with: newTrimmed)
        if result != script { script = result }
    }

    // MARK: - Script formatting

    /// Insert a blank line before every `{Speaker}` and `[Xs]` tag that directly follows a non-empty line. Idempotent — running twice is a no-op. Helps readability on long multi-speaker scripts without the user having to manually click + Enter at every turn boundary (which is prone to clipping strings).
    func formatScript() {
        let lines = script.components(separatedBy: "\n")
        var formatted: [String] = []
        formatted.reserveCapacity(lines.count * 2)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let startsWithTag = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")

            // Insert a blank line BEFORE a tag-line if the previous appended line is non-empty (i.e. text was running into the tag without a paragraph break).
            if startsWithTag,
               let last = formatted.last,
               !last.trimmingCharacters(in: .whitespaces).isEmpty
            {
                formatted.append("")
            }
            formatted.append(line)
        }

        let result = formatted.joined(separator: "\n")
        if result != script { script = result }
    }

    // MARK: - AI generation support

    func applySpeakersFromGeneration(names: [String], voices: [BundledVoice]) {
        guard !names.isEmpty else { return }
        let voiceIDs = voices.map(\.id)
        speakers = names.enumerated().map { i, name in
            MultiTalkSpeaker(name: name, voiceID: voiceIDs[i % voiceIDs.count])
        }
        // Generated cards keep the AI's character names as labels (they match the generated script's tags), but the round-robin voices are Pocket bundled IDs — remap for Fish and honor the current Script Display mode.
        remapSpeakerVoices(to: appState.chatSettings.activeBackend)
        syncScriptTagsToDisplayMode()
    }
}

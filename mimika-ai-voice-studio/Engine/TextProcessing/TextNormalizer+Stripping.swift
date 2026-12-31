//
//  TextNormalizer+Stripping.swift
//  mimika-ai-voice-studio
//
//  Removes text that must not be spoken. Stage directions, emoji, and speech recognition artifacts.

import Foundation

nonisolated extension TextNormalizer {

    // MARK: - Stage-direction stripping
    //
    // LLMs (both the AI-Writer script generator and any chat assistant feeding the Chat-tab TTS) reliably ignore instructions to "no stage directions" and emit parenthetical asides like "(slams fist)", asterisk actions like "*squints*", and bracketed labels like "[whispering]". Strip them at the AI/Chat boundary before the text reaches the script editor or the synthesis pipeline.
    //
    // Backend-aware: the bracket form `[whispering]` is Fish Speech's emotional-tag syntax (Fish uses it as a control signal, not text), so we only strip brackets when the active backend is Pocket-TTS. Parens and asterisks neither model uses meaningfully — both are always stripped. Pause markers `[Xs]` always survive via the bracket rule's negative lookahead.
    //
    // Idempotent; safe to run on already-clean text.

    private static let parenthetical = try! NSRegularExpression(
        // Non-greedy parens. Nested parens aren't handled — a `(He said (loudly))` would leave a trailing `)` after the first pass. Rare enough in practice that a fixpoint loop isn't worth it.
        pattern: #"\([^)]*\)"#,
        options: []
    )

    private static let asteriskAction = try! NSRegularExpression(
        // Matches `*action*`, `**action**`, `***action***`. Requires at least one non-`*` char between the markers so `2 * 3` (no inner content surrounded by *s) doesn't match.
        pattern: #"\*+[^*\n]+\*+"#,
        options: []
    )

    private static let bracketedAside = try! NSRegularExpression(
        // Strip `[whispering]` / `[off-screen]` style asides but PRESERVE `[1.5s]` / `[2s]` pause markers — the negative lookahead `(?!...)` bails when the bracket contents match the pause-marker shape `\d+(\.\d+)?s`. Only fired when the caller passes `stripBracketedTags: true` (Pocket-TTS path).
        pattern: #"\[(?!\s*\d+(?:\.\d+)?\s*s\s*\])[^\]\n]*\]"#,
        options: .caseInsensitive
    )

    /// Strip stage-direction-style markup from `text`.
    ///
    /// - Always stripped: parenthetical asides `(slams fist)` and asterisk actions `*squints*` / `**laughs**`. Neither the Pocket-TTS nor Fish-Speech model uses these meaningfully.
    /// - Conditionally stripped: bracketed tags `[whispering]`. Pass `stripBracketedTags: true` for the Pocket-TTS backend (which pronounces them as garbage); leave `false` (the default) for Fish Speech, where bracketed tokens are emotional-tag control signals and must reach the synthesizer verbatim.
    /// - Always preserved: pause markers `[1.5s]`, speaker tags `{Speaker 1}`. Both use syntax the strip patterns ignore.
    static func stripStageDirections(_ text: String, stripBracketedTags: Bool = false) -> String {
        var working = text

        var regexes: [NSRegularExpression] = [parenthetical, asteriskAction]
        if stripBracketedTags {
            regexes.append(bracketedAside)
        }
        for regex in regexes {
            let range = NSRange(location: 0, length: (working as NSString).length)
            working = regex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
        }

        // Collapse the doubled spaces / dangling space-before-punct that stripping leaves behind. Two passes:
        //   1. `  +` → single space (any run of 2+ spaces)
        //   2. ` ([,.!?;:])` → just the punctuation (no leading space)
        working = working.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
        working = working.replacingOccurrences(of: " ([,.!?;:])", with: "$1", options: .regularExpression)

        // Trim each line individually so a stripped opening direction doesn't leave a leading space at the start of a Multi-Talk speaker block. `\{` speaker tags survive because the patterns above don't touch curly braces.
        let lines = working.components(separatedBy: "\n").map { line in
            line.trimmingCharacters(in: .whitespaces)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Emoji stripping
    //
    // LLMs love emoji (😂🔥😉). Pocket-TTS byte-fallbacks them into noise and the AR loop often glitches hard — users hear garble / runaway tone. Strip at the speech/export boundary; keep them in the on-screen transcript so the chat UI still shows the model’s flair.

    /// Remove emoji and emoji sequences (flags, skin tones, ZWJ families, keycaps). Leaves letters, digits, and ordinary punctuation alone. Idempotent.
    static func stripEmojis(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text {
            if isEmojiLike(ch) { continue }
            out.append(ch)
        }
        // Collapse gaps left by removals (same tidy pass as stage directions).
        var working = out.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
        working = working.replacingOccurrences(of: " ([,.!?;:])", with: "$1", options: .regularExpression)
        let lines = working.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return lines.joined(separator: "\n")
    }

    /// True for emoji grapheme clusters (including multi-scalar sequences). Deliberately false for ASCII digits / `#` / `*` which Unicode sometimes tags as emoji bases for keycap sequences.
    private static func isEmojiLike(_ ch: Character) -> Bool {
        let scalars = ch.unicodeScalars
        // ZWJ / emoji-style VS only *glue* an emoji cluster together — on their own they are not evidence of one. Returning true for any cluster containing them dropped the whole Character, so a plain letter followed by a stray joiner took the letter with it ("foo\u{200D}bar" → "fobar"). Smart-punctuation strips the bare joiner safely once we decline it here.
        let hasGlue = scalars.contains { $0.value == 0x200D || $0.value == 0xFE0F }
        for s in scalars {
            if s.properties.isEmojiPresentation { return true }
            // Regional indicators (flags), skin tones, tag sequences, keycap mark.
            if (0x1F1E6...0x1F1FF).contains(s.value) { return true }
            if (0x1F3FB...0x1F3FF).contains(s.value) { return true }
            if (0xE0020...0xE007F).contains(s.value) { return true }
            if s.value == 0x20E3 { return true }
            // Glue promotes a text-presentation emoji (❤ U+2764) into a real one.
            if hasGlue, s.properties.isEmoji, s.value > 0x00FF { return true }
        }
        // Single-scalar emoji without default presentation (e.g. ☹ U+2639). Skip ASCII so "1" / "#" never disappear.
        if scalars.count == 1, let s = scalars.first {
            if s.properties.isEmoji
                && s.value > 0x00FF
                && !(s.value >= 0x30 && s.value <= 0x39)
                && s.value != 0x23
                && s.value != 0x2A
                // Unicode tags ™ (and friends) Emoji=Yes, so this branch ate it before the substitution table could speak it. Anything the table owns is the table's to handle — strip or expand.
                && !smartPunctScalars.contains(s) {
                return true
            }
        }
        return false
    }

    // MARK: - STT artifact stripping
    //
    // ASR backends can emit non-speech markers as bracketed text like `[music]`, `[silence]`, `[BLANK_AUDIO]`, `[laughter]`, `[applause]`. These flow downstream into the TTS pipeline and get spoken literally ("bracket music bracket") unless we strip them upstream of synthesis.
    //
    // Distinct from `stripStageDirections` because the strip set is a FIXED whitelist of known ASR artifacts — we don't want to strip every bracketed token (Pause markers `[1.5s]` and any legitimate user-intent bracketed content stay). The whitelist is case-insensitive and tolerates spaces / underscores (`[no audio]`, `[BLANK_AUDIO]`, etc.).
    //
    // Add new artifacts here as we see them in console logs — the MultiSpeakerRevoicer logs every transcribed segment so the common ones are easy to spot.

    private static let whisperArtifactRegex = try! NSRegularExpression(
        // Brackets or parens wrapping a known artifact keyword. Asterisk-wrapped variants (`*music*`) are already covered by `stripStageDirections.asteriskAction` when that runs; here we focus on the bracket/paren forms that survive stripStageDirections's default (brackets-preserved) mode.
        //
        // The space/underscore class uses `[ _]*` (zero-or-more) so multi-word artifacts tolerate any combination of separators ASR output sometimes varies separators: `blank_audio`, `blank audio`, `blank _audio` (space then underscore), `BLANK__AUDIO` (double underscore), etc.
        //
        // Compound forms: each keyword optionally followed by a single descriptive word (`music playing`, `music stops`, `audience laughs`, etc.). ASR systems can hallucinate these on content they can't transcribe — historically common on hip-hop rap over music where the backend fell back to descriptors instead of lyrics. The `(?:\s+(?:playing|...))?` non-capture group matches the compound suffix when present without requiring it.
        pattern: #"[\[\(]\s*(silence|blank[ _]*audio|no[ _]*audio|music(?:\s+(?:playing|plays|stops?|starts?|stopping|starting|fading|fades?|over|begins?|ends?|continues?))?|laughter|laughs|laugh|applause|claps|clapping|noise|background[ _]*noise|inaudible|unintelligible|crosstalk|cough|coughs|sigh|sighs|breathing|chuckles?|murmurs?|typing|clicking|static|hissing|footsteps?)\s*[\]\)]"#,
        options: .caseInsensitive
    )

    /// Dialogue-turn arrow emitted by some ASR outputs. Appears both at segment start (`">> Hello"`) and mid-segment (`"What we do. >> There's more"`). Strip with no whitespace consumption so the surrounding text doesn't run together; the subsequent space-collapse pass tidies up.
    private static let whisperDialogueArrowRegex = try! NSRegularExpression(
        pattern: #">>"#,
        options: []
    )

    /// Leading dialogue dash at segment start (`"- That's Hawkins"`). Anchored to the start of the string so internal hyphens in words like `self-help` or `co-worker` survive. Tolerates hyphen-minus, em dash, and en dash. Trailing space requirement keeps it from matching legitimate negative numbers like `-5`.
    private static let whisperLeadingDashRegex = try! NSRegularExpression(
        pattern: #"^\s*[-—–]+\s+"#,
        options: []
    )

    /// Strip the known ASR-emitted non-speech markers (see comment above for the bracketed list) plus dialogue-marker artifacts (`>>`, leading `- `), trailing/leading orphan parens (`"text. ("` → `"text."`), empty paren pairs, and finally drops the whole segment if no letters survive (catches lone parens like `"("`, `"( )"`, `") ( )"` emitted when the backend hallucinates a marker around what was actually silence). Collapses doubled spaces left behind. Safe to call on any text — no-op if no artifacts present.
    static func stripWhisperArtifacts(_ text: String) -> String {
        var out = text
        var range = NSRange(location: 0, length: (out as NSString).length)
        out = whisperArtifactRegex.stringByReplacingMatches(in: out, range: range, withTemplate: "")

        range = NSRange(location: 0, length: (out as NSString).length)
        out = whisperDialogueArrowRegex.stringByReplacingMatches(in: out, range: range, withTemplate: "")

        range = NSRange(location: 0, length: (out as NSString).length)
        out = whisperLeadingDashRegex.stringByReplacingMatches(in: out, range: range, withTemplate: "")

        // Empty paren pairs: `( )`, `(  )`, `()` → drop. These show up when ASR marked something as parenthetical but left it empty (a transcription of a sigh / pause that came out
        // blank).
        out = out.replacingOccurrences(of: #"\(\s*\)"#, with: "", options: .regularExpression)

        // Trailing orphan parens at end of segment (after optional sentence-final punctuation): `"text. ("` → `"text."`, `"text )"` → `"text"`. Strict pattern requires a space before the paren so legitimate compound text like "text(note)" survives.
        out = out.replacingOccurrences(of: #"\s+[\(\)]+\s*$"#, with: "", options: .regularExpression)

        // Leading orphan parens: `") text"` → `"text"`. Same logic.
        out = out.replacingOccurrences(of: #"^\s*[\(\)]+\s+"#, with: "", options: .regularExpression)

        out = out.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: " ([,.!?;:])", with: "$1", options: .regularExpression)
        out = out.trimmingCharacters(in: .whitespaces)

        // Final sanity check: if nothing letter-shaped remains, the segment was entirely ASR noise (parens, punctuation, whitespace). Drop it → TimelineAlignedRenderer skips empty segments so the timeline slot becomes silence instead of a TTS reading of "open paren".
        if !out.contains(where: { $0.isLetter }) {
            return ""
        }
        return out
    }
}

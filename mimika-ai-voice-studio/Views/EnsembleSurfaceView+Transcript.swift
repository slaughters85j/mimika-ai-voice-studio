//
//  EnsembleSurfaceView+Transcript.swift
//  mimika-ai-voice-studio
//
//  The shared transcript. One row per turn with its badges, and the cast chips shown before the first turn.

import SwiftUI

extension EnsembleSurfaceView {

    // MARK: - Transcript

    var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.space3) {
                    if viewModel.turns.isEmpty {
                        VStack(spacing: Theme.space4) {
                            if !viewModel.cast.isEmpty { castRoster }
                            Text("Press Start (or Step) to let the cast talk. You're a peer — type below to jump in anytime.")
                                .font(Theme.fontSM)
                                .foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, Theme.space6 * 2)
                        .padding(.horizontal, Theme.space6)
                    }
                    ForEach(viewModel.turns) { turn in
                        turnRow(turn).id(turn.id)
                    }
                    Color.clear.frame(height: 4).id("tail")
                }
                .padding(.horizontal, Theme.space6)
                .padding(.vertical, Theme.space4)
            }
            .onChange(of: viewModel.turns.last?.content) {
                // No animation — tokens can land more than once per frame, and animating scroll under Liquid Glass melts the main thread.
                proxy.scrollTo("tail", anchor: .bottom)
            }
        }
        .background(Theme.bgPrimary)
    }

    private func turnRow(_ turn: EnsembleTurn) -> some View {
        // Copy / edit / delete on hover, same affordance as Solo. Editing the transcript is how a flattening conversation gets steered: the cast only ever reads `turns`, so trimming a repeated line changes what comes next.
        TranscriptHoverActions(
            entryID: turn.id,
            copyText: turn.content,
            canModify: !viewModel.isRunning,
            onEdit: { editingTurn = turn },
            onDelete: { viewModel.deleteTurn(id: turn.id) }
        ) {
            turnBody(turn)
        }
    }

    private func turnBody(_ turn: EnsembleTurn) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(turn.speakerName)
                    .font(Theme.fontXS).bold()
                    .foregroundStyle(color(for: turn))
                if turn.wasGrenade {
                    grenadeHitBadge
                }
                if turn.wasDirected {
                    directHitBadge
                }
                Spacer(minLength: Theme.space2)
                if let preset = turn.samplingPreset {
                    presetBadge(preset, tint: color(for: turn))
                }
            }
            if !turn.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.space2) {
                        ForEach(turn.attachments) { attachment in
                            ChatAttachmentThumbnail(
                                attachment: attachment,
                                deliveryState: nil,
                                preview: { viewModel.previewAttachment = attachment }
                            )
                        }
                    }
                }
                .padding(.top, 2)
            }
            if !turn.content.isEmpty || turn.wasCutOff {
                // Same renderer Solo uses — tables, fenced code and inline styling. Plain dialogue (nearly every turn) takes the fast path and never touches the parser, which matters because this transcript re-renders on every streamed token.
                MarkdownProseView(
                    source: turn.content + (turn.wasCutOff ? "  — [cut off]" : ""),
                    textColor: Theme.textPrimary,
                    codeBackground: Theme.bgTertiary
                )
            }
        }
        .padding(Theme.space3)
        .background(Theme.bgSecondary)
        .overlay(
            // Warm edge for grenade; accent edge for Direct (grenade wins if both).
            RoundedRectangle(cornerRadius: Theme.radius)
                .strokeBorder(turnHighlightBorder(turn), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
    }

    private func turnHighlightBorder(_ turn: EnsembleTurn) -> Color {
        if turn.wasGrenade { return Theme.warningFG.opacity(0.45) }
        if turn.wasDirected { return Theme.accent.opacity(0.55) }
        return Color.clear
    }

    /// Marks which cast member the armed grenade landed on.
    private var grenadeHitBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame.fill")
                .font(.system(size: 9, weight: .bold))
            Text("Grenade")
                .font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(Theme.warningFG)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Theme.warningFG.opacity(0.16))
        .clipShape(Capsule())
        .accessibilityLabel("Grenade landed on this speaker")
    }

    /// Marks a line that carried a Director's Chair Direct note.
    private var directHitBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "megaphone.fill")
                .font(.system(size: 9, weight: .bold))
            Text("Direct")
                .font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(Theme.accent)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Theme.accent.opacity(0.16))
        .clipShape(Capsule())
        .accessibilityLabel("Director Direct landed on this speaker")
    }

    /// Translucent preset badge in a turn's top-right — the sampling preset the speaker had WHEN this turn was generated (a per-turn snapshot, so changing a preset mid-conversation shows up as old-vs-new across the transcript).
    private func presetBadge(_ preset: SamplingPreset, tint: Color) -> some View {
        Text(preset.displayName)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint.opacity(0.85))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .clipShape(Capsule())
    }

    private func color(for turn: EnsembleTurn) -> Color {
        if turn.isSceneBeat { return Theme.warningFG }
        guard let sid = turn.speakerID,
              let idx = viewModel.cast.firstIndex(where: { $0.id == sid }) else {
            return Theme.accent   // the user
        }
        return Theme.speakerColor(at: idx)
    }

    /// The loaded cast as colored name chips — shown in the empty state so a freshly generated OR reused cast is visibly confirmed before Start.
    private var castRoster: some View {
        VStack(spacing: Theme.space2) {
            Text("CAST").font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
            HStack(spacing: Theme.space2) {
                ForEach(Array(viewModel.cast.enumerated()), id: \.element.id) { idx, persona in
                    HStack(spacing: 5) {
                        Circle().fill(Theme.speakerColor(at: idx)).frame(width: 7, height: 7)
                        Text(persona.name).font(Theme.fontXS).foregroundStyle(Theme.textPrimary)
                    }
                    .padding(.horizontal, Theme.space3)
                    .padding(.vertical, Theme.space1)
                    .background(Theme.bgSecondary)
                    .clipShape(Capsule())
                }
            }
        }
    }
}

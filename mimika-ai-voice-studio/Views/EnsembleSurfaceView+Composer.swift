//
//  EnsembleSurfaceView+Composer.swift
//  mimika-ai-voice-studio
//
//  The human's composer. Text field, image attachments, send, and the mic button.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension EnsembleSurfaceView {

    // MARK: - Composer

    var composer: some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            if viewModel.awaitingInvitedUserTurn {
                // Hug the label (not full-width); generous padding so it reads as a chip.
                HStack(spacing: Theme.space2) {
                    Image(systemName: "person.wave.2.fill")
                        .foregroundStyle(Theme.accent)
                    Text("You're up — \(viewModel.invitedUserTurnSecondsRemaining)s left to type or speak")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.textPrimary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.linear(duration: 0.2), value: viewModel.invitedUserTurnSecondsRemaining)

                    // Forfeit without waiting out the countdown — the invite often lands right after you have already said your piece.
                    Button("Skip") {
                        viewModel.skipInvitedUserTurn()
                    }
                    .buttonStyle(.plain)
                    .font(Theme.fontXS)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, Theme.space3)
                    .padding(.vertical, 3)
                    .background(Theme.accent.opacity(0.18))
                    .clipShape(Capsule())
                    .help("Give up this turn and let the cast carry on")
                    .accessibilityIdentifier("ensemble.composer.skipTurn")
                }
                .padding(12)
                .background(Theme.accent.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("ensemble.composer.yourTurnBanner")
            }
            // Multi-character: speak as cast YOU name or any alias added mid-chat.
            EnsembleCharacterPickerBar(viewModel: viewModel)
            if case let .unavailable(msg) = viewModel.dictation {
                Text(msg).font(Theme.fontXS).foregroundStyle(Theme.warningFG)
            }
            if !viewModel.pendingAttachments.isEmpty {
                ensembleAttachmentTray
            }
            HStack(spacing: Theme.space3) {
                // NSTextView-backed, fixed height — same pattern as Solo's ChatComposerView and ScriptGeneratorModal.
                //
                // NOT cosmetic. `TextField(axis: .vertical)` has no intrinsic width cap, so the enclosing HStack asks it how wide it wants to be, and answering means re-shaping the WHOLE draft through CoreText. A 15 s trace of a large pasted block showed the main thread in OpenType glyph positioning — `OTL::GPOS::ApplyPairPos`, `PairSet::ValuePair`, variable-font `ItemVariationStore` — for the entire recording, and the stall persisted for as long as the text sat in the field. A fixed-height editor advertises no content-dependent size, so nothing re-measures it.
                ZStack(alignment: .topLeading) {
                    if viewModel.draft.isEmpty {
                        Text(viewModel.awaitingInvitedUserTurn ? "Your line…" : "Jump in…")
                            .font(Theme.fontSM)
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, Theme.space4 + 4)
                            .padding(.vertical, Theme.space3)
                            .allowsHitTesting(false)
                    }
                    MacTextEditor(
                        text: $viewModel.draft,
                        accessibilityID: "ensemble.composer.field",
                        onSubmit: { viewModel.submitUserTurn() },
                        onContentHeightChange: { contentHeight in
                            // Cap ≈ the old `.lineLimit(1...4)`; longer drafts scroll.
                            composerHeight = min(max(contentHeight + 4, 42), 100)
                        }
                    )
                    .padding(.horizontal, Theme.space4 - 4)
                    .padding(.vertical, 2)
                }
                .frame(height: composerHeight)
                .themeInputField()

                if viewModel.supportsVision {
                    Button(action: chooseImages) {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(Theme.bgTertiary)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Add images")
                    .accessibilityIdentifier("ensemble.composer.addImages")
                }

                micButton

                Button(action: { viewModel.submitUserTurn() }) {
                    Text("Send")
                        .font(Theme.fontSMBold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, Theme.space4)
                        .padding(.vertical, Theme.space3)
                        .background(viewModel.canSubmitUserTurn ? Theme.accent : Color.gray.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.canSubmitUserTurn)
                .accessibilityIdentifier("ensemble.composer.send")
            }
        }
        .padding(.horizontal, Theme.space6)
        .padding(.vertical, Theme.space3)
        .background(Theme.bgPrimary)
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radius)
                .stroke(
                    dropIsTargeted ? Theme.accent : Color.clear,
                    style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                )
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard viewModel.shouldHandleImageDrop(urls) else { return false }
            Task { await viewModel.importImageURLs(urls) }
            return true
        } isTargeted: { dropIsTargeted = $0 }
    }

    private var ensembleAttachmentTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.space2) {
                ForEach(viewModel.pendingAttachments) { attachment in
                    ChatAttachmentThumbnail(
                        attachment: attachment,
                        deliveryState: nil,
                        remove: { viewModel.removePendingAttachment(id: attachment.id) },
                        preview: { viewModel.previewAttachment = attachment }
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("ensemble.composer.attachmentTray")
    }

    /// Open the same multi-image picker Solo Chat uses.
    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.title = "Add Images"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.png, .jpeg]
            + [UTType(filenameExtension: "webp")].compactMap { $0 }
        guard panel.runModal() == .OK else { return }
        Task { await viewModel.importImageURLs(panel.urls) }
    }

    // MARK: - Mic button (barge-in) — mirrors ChatView

    private var micButton: some View {
        Button(action: { viewModel.micButtonTapped() }) {
            ZStack {
                Circle().fill(micButtonBG).frame(width: 36, height: 36)
                if viewModel.dictation == .listening {
                    // Pulse ring while listening.
                    TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let scale = 1.0 + 0.25 * (0.5 + 0.5 * sin(t * 4))
                        Circle()
                            .stroke(Theme.errorFG.opacity(0.5), lineWidth: 2)
                            .frame(width: 36, height: 36)
                            .scaleEffect(scale)
                            .opacity(2.0 - scale)
                    }
                }
                Image(systemName: micButtonIcon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
        .help(micButtonHelp)
        .accessibilityIdentifier("ensemble.composer.micButton")
        .accessibilityLabel(micButtonHelp)
    }

    private var micButtonIcon: String {
        switch viewModel.dictation {
        case .idle, .unavailable: return "mic.fill"
        case .listening:          return "stop.fill"
        case .ready:              return "paperplane.fill"
        }
    }

    private var micButtonBG: Color {
        switch viewModel.dictation {
        case .idle:        return Theme.bgTertiary
        case .listening:   return Theme.errorFG
        case .ready:       return Theme.accent
        case .unavailable: return Color.gray.opacity(0.5)
        }
    }

    private var micButtonHelp: String {
        switch viewModel.dictation {
        case .idle:                 return "Interrupt and speak"
        case .listening:            return "Stop listening"
        case .ready:                return "Send your turn"
        case let .unavailable(msg): return msg
        }
    }
}

//
//  SpeakerIsolatorFooter.swift
//  mimika-ai-voice-studio
//
//  The Speaker Isolator sheet's bottom bar. Progress and Stop while working, Isolate before a pass, and Export or Change Voices after one.

import SwiftUI

// MARK: - SpeakerIsolatorFooter

struct SpeakerIsolatorFooter: View {

    @Bindable var viewModel: SpeakerIsolatorViewModel
    let onCancel: () -> Void
    let onChangeVoices: () -> Void

    var body: some View {
        HStack(spacing: Theme.space3) {
            if viewModel.status.isWorking {
                ProgressView()
                    .controlSize(.small)
                Text(workingLabel)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Stop") { viewModel.cancel() }
                    .buttonStyle(.plain)
                    .font(Theme.fontSMBold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(Theme.errorFG)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            } else if viewModel.speakers.isEmpty {
                Spacer()
                Button("Cancel") { onCancel() }
                    .buttonStyle(.plain)
                    .font(Theme.fontSM)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(Theme.bgTertiary)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))

                Button("Isolate Speakers") { viewModel.convertAndIsolate() }
                    .buttonStyle(.plain)
                    .font(Theme.fontSMBold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(viewModel.canConvertAndIsolate ? Theme.accent : Theme.bgTertiary)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                    .disabled(!viewModel.canConvertAndIsolate)
            } else {
                // Post-isolation: export + change-voices actions
                Spacer()

                Button("Export Isolated…") { viewModel.exportAllIsolated() }
                    .buttonStyle(.plain)
                    .font(Theme.fontSM)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(Theme.bgTertiary)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                    // Only exportable from a COMPLETED pass. A mid-pipeline failure now preserves the (mix-derived) speaker rows for context, but those shouldn't be exported — gate on `.done` so `.error` can't export them.
                    .disabled(!viewModel.status.isDone)
                    .help(viewModel.status.isDone
                          ? "Save each speaker's isolated track"
                          : "Re-run isolation before exporting — the last pass didn't complete")

                Button("Change Voices…") { onChangeVoices() }
                    .buttonStyle(.plain)
                    .font(Theme.fontSMBold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(viewModel.hasAnyActionableChange ? Theme.accent : Theme.bgTertiary)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                    .disabled(!viewModel.hasAnyActionableChange || !viewModel.status.isDone)
                    .help(!viewModel.status.isDone
                          ? "Re-run isolation first — the last pass didn't complete"
                          : viewModel.hasAnyActionableChange
                          ? "Re-voice / passthrough / discard each row per its picker selection, then combine into one track"
                          : "Change at least one row's dropdown (pick a voice OR Discard) to enable")
            }
        }
        .padding(.horizontal, Theme.space4)
        .padding(.bottom, Theme.space4)
    }

    private var workingLabel: String {
        switch viewModel.status {
        case .downloadingModels(let progress):
            if let progress {
                return "Downloading diarization models… \(Int(progress * 100))%"
            }
            return "Downloading diarization models…"
        case .downloadingSeparationModels(let progress):
            if let progress {
                return "Downloading separation models… \(Int(progress * 100))%"
            }
            return "Downloading separation models…"
        case .loadingAudio:
            return "Loading audio…"
        case .diarizing:
            return "Detecting speakers…"
        case .isolating:
            return "Splitting speaker tracks…"
        case let .separatingSources(chunk, total, etaSec):
            return SeparationProgressLabel.label(chunk: chunk, total: total, etaSec: etaSec)
        case .preparingRevoice:
            return "Preparing to re-voice…"
        case let .revoicing(speakerID, current, total):
            let label = displayNameForSpeaker(speakerID)
            return "Re-voicing \(label): segment \(current) of \(total)…"
        case .muxingVideo:
            return "Re-encoding video…"
        default:
            return ""
        }
    }

    private func displayNameForSpeaker(_ id: String) -> String {
        viewModel.speakers.first(where: { $0.id == id })?.displayName ?? id
    }
}

//
//  VoiceManagerView.swift
//  mimika-ai-voice-studio
//
//  Central voice management. Multi-step import flow:
//  1. Drop/upload → 2. Save Preset → 3. Enhancement Studio (settings) → 4. Enhancing (progress) → 5. Comparison (A/B) → voices list.

import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Import step

enum ImportStep: Equatable {
    case dropZone
    case record
    /// WP-VMI-2: video was dropped — diarize it and let the user pick a speaker as the new voice's reference audio (VoiceFromVideoView).
    case extractVoice
    case savePreset
    case enhancementSettings
    case enhancing
    case comparison
}

struct VoiceManagerView: View {
    @Binding var isPresented: Bool
    var onEncodeVoice: ((String) -> Void)?
    /// `(voiceID, enableDenoise)` — wires the in-view enableDenoise toggle through to `VoiceEnhancer.enhance(..., denoise:)`. The pipeline soft-falls-back to BWE+LR-merge only when the ULUNAS .mlpackage isn't installed, regardless of this flag.
    var onEnhanceVoice: ((String, Bool) -> Void)?
    /// Reject-enhancement path calls this to cancel any in-flight background Fish encode + Pocket-TTS KV bake that would otherwise persist rejected-audio codes / KV. Pairs with `voiceImportQueue` in `ContentView`.
    var onCancelEncode: ((String) -> Void)?
    /// WP-VMI-2: builds the Speaker Isolator VM the voice-from-video step drives (needs the engine + Demucs separator, which only ContentView can supply). Returns nil while the engine is still loading — video drops surface a "try again in a moment" note.
    var makeIsolatorVM: () -> SpeakerIsolatorViewModel? = { nil }

    @State var showImporter = false
    @State var importStep: ImportStep = .dropZone
    @State var pendingFileURL: URL?
    // Voice-from-video state (WP-VMI-2). The VM lives only for the duration of one extraction flow; discarded on handoff or cancel.
    @State var extractVM: SpeakerIsolatorViewModel?
    @State var pendingVideoURL: URL?
    @State var dropError: String?
    @State var voiceName = ""
    @State var voiceDescription = ""
    // Default OFF: enhancement can still introduce perceptible artifacts on clean source audio, which is a worse default than leaving the user's recording untouched. Users who want LavaSR opt in per voice. Revisit after the clean-vs-noisy listening pass (MAVS-31).
    @State var enableEnhancement = false
    @State var enableDenoise = true
    @State var rmsTargetDB: Float = -16.0
    @State var savedVoiceID: String?
    @State var isDropTargeted = false
    @State private var voiceToDelete: Voice?
    @State var encodingComplete = false

    /// `true` when the user entered Enhancement Studio via the inline-row "Enhance" badge (re-enhancing an existing voice) rather than via the new-voice import flow. Drives the divergent reject behavior: import-reject deletes the whole voice; re-enhance-reject just drops the enhancement WAV + flips `isEnhanced` back to false (the voice itself stays).
    @State var isReEnhanceMode: Bool = false

    // Orphan recovery state (step 5). Populated on appear; UI section only renders when non-empty.
    @State var orphans: [OrphanedVoice] = []
    @State var orphanNames: [String: String] = [:]
    @State var orphanError: String? = nil
    @State var orphanToDelete: OrphanedVoice?

    // Surfaces failures from the import flow (name collision, disk I/O, conversion) inline on the Save Voice Preset screen. Previously the catch in saveVoiceAndProceed only printed — the user saw the Save button do nothing.
    @State var importError: String? = nil

    // Audio playback for comparison + orphan preview
    @State var isPlayingOriginal = false
    @State var isPlayingEnhanced = false
    @State var playingOrphanID: String?
    @State var audioPlayer: AVAudioPlayer?
    /// Longest stretch of a clip that any preview plays, in seconds.
    let previewDuration: TimeInterval = 8.0

    // Enhanced-track analysis for the comparison screen (WP-VMI-3):
    // cached samples drive the gained Play B preview; the magnitude histogram drives the live peak-limiting readout under the slider.
    @State var enhancedSamples: [Float]?
    @State var enhancedSampleRate: Int = 48_000
    @State var clipAnalysis: ClipHeadroom?

    var body: some View {
        ModalContainer(title: modalTitle, onClose: dismiss) {
            VStack(alignment: .leading, spacing: Theme.space4) {
                switch importStep {
                case .dropZone:
                    dropZoneView
                    Divider().background(Theme.borderColor)
                    voicesList
                    if !orphans.isEmpty {
                        Divider().background(Theme.borderColor)
                        orphansSection
                    }
                    Divider().background(Theme.borderColor)
                    doneButton
                case .record:
                    VoiceRecorderView(
                        onUse: { url, name in
                            pendingFileURL = url
                            voiceName = name
                            voiceDescription = ""
                            importError = nil
                            importStep = .savePreset
                        },
                        onCancel: { importStep = .dropZone }
                    )
                    // Fill the modal's full height so the record step doesn't shrink the sheet relative to the drop-zone step.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                case .extractVoice:
                    if let vm = extractVM, let src = pendingVideoURL {
                        VoiceFromVideoView(
                            viewModel: vm,
                            sourceURL: src,
                            onUseVoice: { url, suggestedName in
                                // Hand the extracted reference to the standard import flow — from here it's the same naming → (optional LavaSR) → save → encode-queue path as any WAV.
                                vm.cancel()
                                extractVM = nil
                                pendingVideoURL = nil
                                pendingFileURL = url
                                voiceName = suggestedName
                                voiceDescription = ""
                                importError = nil
                                importStep = .savePreset
                            },
                            onCancel: { resetImport() }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                case .savePreset:
                    savePresetView
                case .enhancementSettings:
                    enhancementSettingsView
                case .enhancing:
                    enhancingView
                case .comparison:
                    comparisonView
                }
            }
            // Tall enough that the voices list AND the recovery section both get full room — at 600 they fought over the leftovers.
            .frame(maxWidth: 560, maxHeight: 900)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.wav, .mp3, .aiff, .audio, .movie, .mpeg4Movie],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                if Self.isVideoFile(url) {
                    startVideoExtract(url)
                } else {
                    pendingFileURL = url
                    voiceName = url.deletingPathExtension().lastPathComponent
                    voiceDescription = ""
                    importStep = .savePreset
                }
            }
        }
        .task {
            await verifyAndEncodeVoices()
            refreshOrphans()
        }
        .alert("Delete Voice", isPresented: Binding(
            get: { voiceToDelete != nil },
            set: { if !$0 { voiceToDelete = nil } }
        )) {
            Button("Cancel", role: .cancel) { voiceToDelete = nil }
            Button("Delete", role: .destructive) {
                if let voice = voiceToDelete {
                    VoiceManager.shared.deleteVoice(id: voice.id)
                    voiceToDelete = nil
                }
            }
        } message: {
            Text("Delete \"\(voiceToDelete?.name ?? "")\"? This removes the voice and all its encoded data.")
        }
    }

    private var modalTitle: String {
        switch importStep {
        case .dropZone: return "Voice Manager"
        case .record: return "Record Voice"
        case .extractVoice: return "Extract Voice from Video"
        case .savePreset: return "Save Voice Preset"
        case .enhancementSettings, .enhancing, .comparison: return "Enhancement Studio"
        }
    }

    private func dismiss() {
        stopPlayback()
        switch importStep {
        case .dropZone:
            isPresented = false
        case .record, .savePreset, .extractVoice:
            // Nothing persisted yet — discard the pending file/recording (and cancel any in-flight diarization for the video step).
            resetImport()
        case .enhancementSettings:
            // Enhancement hasn't run yet. Import flow: same as the Cancel button (keep the gate-A-saved voice, encode the original). Re-enhance on an existing voice: nothing to undo.
            if isReEnhanceMode { resetImport() } else { skipEnhancement() }
        case .enhancing, .comparison:
            // WP-VMI-1: closing mid-Enhancement-Studio must NOT silently auto-accept. The old close handler just reset the UI and let the in-flight enhance+encode Task run to completion — an un-auditioned enhancement became the voice. Treat close as "abandon the enhancement, keep the saved voice with its ORIGINAL audio".
            abandonEnhancementFlow()
        }
    }

    func resetImport() {
        stopPlayback()
        extractVM?.cancel()
        extractVM = nil
        pendingVideoURL = nil
        dropError = nil
        importStep = .dropZone
        pendingFileURL = nil
        voiceName = ""
        voiceDescription = ""
        savedVoiceID = nil
        encodingComplete = false
        importError = nil
        isReEnhanceMode = false
        enhancedSamples = nil
        clipAnalysis = nil
    }

    private func verifyAndEncodeVoices() async {
        let needsEncoding = VoiceManager.shared.verifyVoiceStates()
        for voiceID in needsEncoding { onEncodeVoice?(voiceID) }
    }

    // MARK: - Shared components

    var voiceNameHeader: some View {
        Group {
            if let id = savedVoiceID, let name = VoiceManager.shared.voice(for: id)?.name {
                HStack(spacing: 6) {
                    Text("Voice:").font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
                    Text(name).font(Theme.fontSMBold).foregroundStyle(Theme.textPrimary)
                }
            }
        }
    }

    func cancelButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Cancel").font(Theme.fontSM).foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, Theme.space4).padding(.vertical, Theme.space2)
        }
        .buttonStyle(.plain)
    }

    func primaryButton(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.fontSMBold).foregroundStyle(.white)
                .padding(.horizontal, Theme.space4).padding(.vertical, Theme.space2)
                .background(enabled ? Theme.accent : Color.gray.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var doneButton: some View {
        HStack {
            Spacer()
            primaryButton("Done", action: { isPresented = false })
        }
    }

    // MARK: - Voices list

    private var voicesList: some View {
        let voices = VoiceManager.shared.voices
        return VStack(alignment: .leading, spacing: Theme.space3) {
            HStack {
                Text("My Voices").font(Theme.fontSMBold).foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(voices.count)").font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
            }
            if voices.isEmpty {
                Text("No voices yet. Drop or upload a recording above.")
                    .font(Theme.fontXS).foregroundStyle(Theme.textSecondary).padding(.vertical, Theme.space2)
            } else {
                ScrollView {
                    VStack(spacing: Theme.space1) {
                        ForEach(voices) { voice in voiceRow(voice) }
                    }
                }
                // minHeight matters: ScrollViews are infinitely compressible, so when the fixed-height Recover-from-Disk rows appear the layout squeezed this list to zero (user-reported: "My Voices no longer displays").
                .frame(minHeight: 140, maxHeight: 280)
            }
        }
    }

    private func voiceRow(_ voice: Voice) -> some View {
        HStack(spacing: Theme.space3) {
            Text(voice.name).font(Theme.fontSM).foregroundStyle(Theme.textPrimary).lineLimit(1)
            Spacer()
            // Enhancement state: green "Enhanced" badge if done, orange clickable "Enhance" badge to kick off the LavaSR pipeline if not. Pulled out of `statusBadges` because the click target + colored styling don't fit the plain-string badge model.
            enhancementBadge(voice)
            ForEach(statusBadges(voice), id: \.self) { badge in
                Text(badge).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.bgTertiary).clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            }
            // Per-voice seed editor (assign / edit value / remove).
            SeedControl(voiceID: "imported:\(voice.id)", style: .manager)
            Button(action: { voiceToDelete = voice }) {
                Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(Theme.errorFG)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.space3).padding(.vertical, Theme.space2)
        .background(Theme.bgTertiary.opacity(0.3)).clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
    }

    /// LavaSR enhancement badge for the inline voice row. Two states:
    ///   * `voice.isEnhanced == true`  → green "Enhanced" (static label)
    ///   * otherwise                     → orange "Enhance" (clickable)
    ///
    /// Click on the orange badge routes into the existing Enhancement Studio state machine via `enterEnhancementStudio(for:)` — same screens the import flow uses (settings → enhancing → comparison → accept / reject). The Enhanced Studio handles polling, the comparison A/B audition, and the catalog refresh that ripples through to the ✨ sparkle on enhanced-voice pickers (`ChatSettingsView`, `SpeakerRow`).
    @ViewBuilder
    private func enhancementBadge(_ voice: Voice) -> some View {
        if voice.isEnhanced {
            Text("Enhanced")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.successFG)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Theme.successFG.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
        } else {
            Button(action: { enterEnhancementStudio(for: voice.id) }) {
                Text("Enhance")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.warningFG)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.warningFG.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            }
            .buttonStyle(.plain)
            .help("Open Enhancement Studio for this voice")
        }
    }

    private func statusBadges(_ voice: Voice) -> [String] {
        var b: [String] = []
        // "Enhanced" is rendered by `enhancementBadge(_:)` with its own green styling + clickable variant. Don't double up here.
        if voice.cachedCodesPath != nil && voice.pocketTTSKVPath != nil { b.append("Ready") }
        else if voice.cachedCodesPath != nil || voice.pocketTTSKVPath != nil { b.append("Partial") }
        else { b.append("Pending") }
        return b
    }
}

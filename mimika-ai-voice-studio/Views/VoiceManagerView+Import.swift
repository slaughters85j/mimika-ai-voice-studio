//
//  VoiceManagerView+Import.swift
//  mimika-ai-voice-studio
//
//  Bringing a new voice in. The drop zone, the save preset step, the drop handler, and voice from video.

import SwiftUI
import UniformTypeIdentifiers

extension VoiceManagerView {

    // MARK: - Step 1: Drop zone

    var dropZoneView: some View {
        VStack(spacing: Theme.space3) {
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                Text("Reference Audio")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(Theme.textPrimary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: { showImporter = true }) {
                VStack(spacing: Theme.space3) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 32))
                        .foregroundStyle(Theme.textSecondary)
                    Text("Drop Audio or Video Here")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textPrimary)
                    Text("- or -")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.textSecondary)
                    Text("Click to Upload")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.accent)
                    Text("Drop a video to pull a voice out of any clip — the app detects the speakers and you pick one.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.space6)
                .background(isDropTargeted ? Theme.bgTertiary : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radius)
                        .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 4]))
                        .foregroundStyle(isDropTargeted ? Theme.accent : Theme.borderColor)
                )
            }
            .buttonStyle(.plain)
            .onDrop(of: [.audio, .movie, .mpeg4Movie, .fileURL], isTargeted: $isDropTargeted) { handleDrop($0) }

            if let err = dropError {
                Text(err)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.errorFG)
            }

            Button(action: { importStep = .record }) {
                HStack(spacing: Theme.space2) {
                    Image(systemName: "mic.fill").font(.system(size: 13))
                    Text("Record Voice").font(Theme.fontSM)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.space3)
                .background(Theme.badgeSingleFG)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voiceManager.recordButton")
        }
    }

    // MARK: - Step 2: Save preset

    var savePresetView: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            if let url = pendingFileURL {
                sourceLabel(url.lastPathComponent)
            }

            labeledField("Voice Name *", placeholder: "e.g., My Voice, John's Voice", text: $voiceName)
            labeledField("Description (optional)", placeholder: "e.g., Male, casual tone", text: $voiceDescription)

            Toggle(isOn: $enableEnhancement) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enhance with LavaSR")
                        .font(Theme.fontXS)
                    Text("Best for noisy or low-quality recordings. May introduce artifacts on clean audio.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                }
                .foregroundStyle(Theme.textPrimary)
            }
            .toggleStyle(.checkbox)

            if let err = importError {
                Text(err)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.errorFG)
            }

            HStack {
                cancelButton(action: resetImport)
                Spacer()
                primaryButton("Save Voice", enabled: !voiceName.trimmingCharacters(in: .whitespaces).isEmpty, action: saveVoiceAndProceed)
            }
        }
    }

    private func sourceLabel(_ filename: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.fill").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            Text("Source: \(filename)").font(Theme.fontXS).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .padding(.horizontal, Theme.space3)
        .padding(.vertical, Theme.space2)
        .background(Theme.bgTertiary)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
    }

    private func labeledField(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            Text(label).font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain).font(Theme.fontSM).foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, Theme.space3).padding(.vertical, Theme.space2)
                .themeInputField()
        }
    }

    // MARK: - Save action

    private func saveVoiceAndProceed() {
        guard let url = pendingFileURL else { return }
        let name = voiceName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        // File-importer URLs are security-scoped (start returns true); drag-dropped URLs are not (start returns false). Treat the scope as best-effort instead of a guard — if we can't claim it we still try to read, which works for the drag-drop case.
        let didStartScope = url.startAccessingSecurityScopedResource()
        defer { if didStartScope { url.stopAccessingSecurityScopedResource() } }
        importError = nil
        do {
            let voice = try VoiceManager.shared.importVoice(from: url, name: name)
            if !voiceDescription.isEmpty { VoiceManager.shared.setDescription(voiceDescription, for: voice.id) }
            savedVoiceID = voice.id
            if enableEnhancement {
                importStep = .enhancementSettings
            } else {
                // Skip enhancement, just encode
                onEncodeVoice?(voice.id)
                resetImport()
            }
        } catch {
            // Surface the failure inline on the save-preset screen (LocalizedError → errorDescription for our typed errors; localizedDescription for system errors like disk full).
            let message: String
            if let typed = error as? LocalizedError, let desc = typed.errorDescription {
                message = desc
            } else {
                message = error.localizedDescription
            }
            importError = message
            print("[VoiceManager] import failed: \(error)")
        }
    }

    // MARK: - Drop handler

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        // Video first (WP-VMI-2): an .mp4/.mov routes into the speaker-extraction flow. Checked before .audio because AV containers conform to audiovisual-content, not .audio — but a provider could plausibly register both.
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.movie.identifier) { item, _ in
                if let url = item as? URL {
                    DispatchQueue.main.async { startVideoExtract(url) }
                }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.audio.identifier) { item, _ in
                if let url = item as? URL {
                    DispatchQueue.main.async {
                        pendingFileURL = url
                        voiceName = url.deletingPathExtension().lastPathComponent
                        importStep = .savePreset
                    }
                }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    DispatchQueue.main.async {
                        if Self.isVideoFile(url) {
                            startVideoExtract(url)
                        } else {
                            pendingFileURL = url
                            voiceName = url.deletingPathExtension().lastPathComponent
                            importStep = .savePreset
                        }
                    }
                }
            }
            return true
        }
        return false
    }

    // MARK: - Voice from video (WP-VMI-2)

    /// True for AV containers (.mp4/.mov/.m4v/…) that should route into the speaker-extraction flow instead of the direct import. Audio-only formats (.m4a included) conform to .audio, not .movie, so they keep the existing path.
    static func isVideoFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return false
        }
        return type.conforms(to: .movie)
    }

    /// Kick off diarization on a dropped video with a dedicated isolator VM. Audio preservation is forced ON (no toggle): when the HTDemucs model is installed the picked voice comes from the vocals stem (background stripped); when it's missing the VM soft-falls back to the mix and VoiceFromVideoView surfaces the install banner.
    func startVideoExtract(_ url: URL) {
        guard let vm = makeIsolatorVM() else {
            dropError = "The speech engine is still loading — drop the video again in a moment."
            return
        }
        dropError = nil
        vm.audioPreservationEnabled = true
        vm.setInputAudio(url)
        extractVM = vm
        pendingVideoURL = url
        importStep = .extractVoice
        vm.convertAndIsolate()
    }
}

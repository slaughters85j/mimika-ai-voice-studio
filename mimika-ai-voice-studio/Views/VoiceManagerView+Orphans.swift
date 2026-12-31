//
//  VoiceManagerView+Orphans.swift
//  mimika-ai-voice-studio
//
//  Recover from Disk. Lists voice files that have no catalog row and lets the user preview, adopt or delete them.

import SwiftUI

extension VoiceManagerView {

    // MARK: - Orphan recovery (step 5)

    var orphansSection: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            HStack {
                Text("Recover from Disk")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(orphans.count)")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.textSecondary)
            }
            Text("\(orphans.count) voice file\(orphans.count == 1 ? "" : "s") on disk \(orphans.count == 1 ? "is" : "are") missing a catalog row. Preview, name, and adopt to restore.")
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)

            // Bounded + scrollable so a pile of orphans can't crowd the My Voices list out of the sheet — with a minHeight so the squeeze can't go the other way either (both sections keep usable room; the sheet itself is tall enough for both).
            ScrollView {
                VStack(spacing: Theme.space1) {
                    ForEach(orphans) { orphan in orphanRow(orphan) }
                }
            }
            .frame(minHeight: 130, maxHeight: 230)

            if let err = orphanError {
                Text(err)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.errorFG)
            }
        }
        // Attached here (not on ModalContainer) so it can't collide with the voiceToDelete alert already living on the outer view.
        .alert("Delete Recovered File", isPresented: Binding(
            get: { orphanToDelete != nil },
            set: { if !$0 { orphanToDelete = nil } }
        )) {
            Button("Cancel", role: .cancel) { orphanToDelete = nil }
            Button("Delete", role: .destructive) {
                if let orphan = orphanToDelete {
                    deleteOrphan(orphan)
                    orphanToDelete = nil
                }
            }
        } message: {
            Text("Permanently delete recording \(orphanToDelete.map { String($0.id.prefix(8)) } ?? "")\(orphanToDelete.flatMap { o in orphanMetaLabel(o).isEmpty ? nil : " (\(orphanMetaLabel(o)))" } ?? "") from disk? This cannot be undone.")
        }
    }

    private func deleteOrphan(_ orphan: OrphanedVoice) {
        if playingOrphanID == orphan.id { stopPlayback() }
        VoiceManager.shared.deleteOrphan(id: orphan.id)
        orphans.removeAll { $0.id == orphan.id }
        orphanNames[orphan.id] = nil
    }

    private func orphanRow(_ orphan: OrphanedVoice) -> some View {
        let nameBinding = Binding<String>(
            get: { orphanNames[orphan.id] ?? "Recovered \(orphan.id.prefix(8))" },
            set: { orphanNames[orphan.id] = $0 }
        )
        // Two lines: identification (preview + tag + clip metadata + badges) above action (name + Adopt). The single-line layout left the name field a sliver and gave the user nothing to identify the clip by.
        return VStack(alignment: .leading, spacing: Theme.space2) {
            HStack(spacing: Theme.space2) {
                // Audition the clip — the UUID alone says nothing about which recording this is.
                Button(action: { playOrphan(orphan) }) {
                    Image(systemName: playingOrphanID == orphan.id ? "stop.fill" : "play.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 20, height: 20)
                        .background(Theme.accent.opacity(0.15))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Preview this recording")

                // UUID prefix as a small mono-styled tag
                Text(String(orphan.id.prefix(8)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.bgTertiary)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))

                Text(orphanMetaLabel(orphan))
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.textSecondary)

                Spacer()

                // Companion-file indicators
                HStack(spacing: 2) {
                    if orphan.hasCodes {
                        indicatorBadge("codes", color: Theme.accent)
                    }
                    if orphan.hasEnhanced {
                        indicatorBadge("✨", color: Theme.accent)
                    }
                    if !orphan.hasKV {
                        // WAV-only orphan (WP-VMI-1): adoption queues a re-encode to rebuild the missing codes/KV.
                        indicatorBadge("re-encode", color: Theme.warningFG)
                    }
                }

                // Decline path: permanently remove the files so this clip stops resurfacing on every scan.
                Button(action: { orphanToDelete = orphan }) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.errorFG)
                }
                .buttonStyle(.plain)
                .help("Delete this recording from disk")
            }

            HStack(spacing: Theme.space2) {
                TextField("Voice name", text: nameBinding)
                    .textFieldStyle(.plain)
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, Theme.space2).padding(.vertical, Theme.space1)
                    .themeInputField()

                Button(action: { adoptOrphan(orphan) }) {
                    Text("Adopt")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Theme.space3).padding(.vertical, Theme.space1)
                        .background(Theme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.space3).padding(.vertical, Theme.space2)
        .background(Theme.bgTertiary.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
    }

    /// "0:07 · Jul 15" — clip length + file date, the human-readable hints for telling recovered clips apart (the original names were lost with their catalog rows; the user re-names on adoption).
    private func orphanMetaLabel(_ orphan: OrphanedVoice) -> String {
        var parts: [String] = []
        if let dur = orphan.durationSec {
            let total = Int(dur.rounded())
            parts.append(String(format: "%d:%02d", total / 60, total % 60))
        }
        if let created = orphan.createdAt {
            parts.append(created.formatted(.dateTime.month(.abbreviated).day()))
        }
        return parts.joined(separator: " · ")
    }

    private func indicatorBadge(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9))
            .foregroundStyle(color)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
    }

    func refreshOrphans() {
        orphans = VoiceManager.shared.scanForOrphans()
        // Prune the typed-name cache for orphans that vanished (already adopted or files removed).
        let live = Set(orphans.map(\.id))
        orphanNames = orphanNames.filter { live.contains($0.key) }
    }

    private func adoptOrphan(_ orphan: OrphanedVoice) {
        if playingOrphanID == orphan.id { stopPlayback() }
        let name = orphanNames[orphan.id] ?? "Recovered \(orphan.id.prefix(8))"
        do {
            let voice = try VoiceManager.shared.adoptOrphan(id: orphan.id, name: name)
            // WP-VMI-1: WAV-only orphans (and KV-orphans missing Fish codes) need their encode artifacts rebuilt — queue it now rather than leaving the voice "Partial"/"Pending" until the next Voice Manager open.
            if voice.cachedCodesPath == nil || voice.pocketTTSKVPath == nil {
                onEncodeVoice?(voice.id)
            }
            orphans.removeAll { $0.id == orphan.id }
            orphanNames[orphan.id] = nil
            orphanError = nil
        } catch let error as VoiceManager.OrphanAdoptionError {
            orphanError = error.errorDescription
        } catch {
            orphanError = "Adoption failed: \(error.localizedDescription)"
        }
    }
}

//
//  VoiceManagerView+Enhancement.swift
//  mimika-ai-voice-studio
//
//  The Enhancement Studio. Settings, progress, the A/B comparison, and the enhance, skip, accept, reject, redo and abandon actions.

import SwiftUI

extension VoiceManagerView {

    // MARK: - Step 3: Enhancement settings

    var enhancementSettingsView: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            voiceNameHeader

            VStack(alignment: .leading, spacing: Theme.space3) {
                Text("Enhancement Settings")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(Theme.textPrimary)

                HStack(spacing: Theme.space2) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.accent)
                    Text("LavaSR bandwidth extension works best on noisy or low-quality recordings. Clean studio audio may sound worse after enhancement.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(Theme.space2)
                .background(Theme.accent.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))

                Toggle(isOn: $enableDenoise) {
                    Text("Denoise")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textPrimary)
                }
                .toggleStyle(.switch)
                .tint(Theme.accent)

                VStack(alignment: .leading, spacing: Theme.space1) {
                    HStack {
                        Text("RMS Target Level")
                            .font(Theme.fontXS)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("\(Int(rmsTargetDB)) dB")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    Slider(value: $rmsTargetDB, in: -30...(-6), step: 1)
                        .tint(Theme.accent)
                    HStack {
                        Text("Quieter (-30)")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("Louder (-6)")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Text("How loud this voice speaks during synthesis. After enhancing you can audition it on Play B and push it as loud as it'll go before clipping — the comparison screen shows the headroom.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                cancelButton(action: { skipEnhancement() })
                Spacer()
                primaryButton("Enhance", action: { runEnhancement() })
            }
        }
    }

    // MARK: - Step 4: Enhancing

    var enhancingView: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            voiceNameHeader

            VStack(alignment: .leading, spacing: Theme.space3) {
                Text("Enhancement Settings")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(Theme.textPrimary)

                HStack(spacing: Theme.space2) {
                    Text("Denoise")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text(enableDenoise ? "On" : "Off")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textPrimary)
                }

                HStack(spacing: Theme.space2) {
                    Text("RMS Target Level")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text("\(Int(rmsTargetDB)) dB")
                        .font(Theme.fontSM)
                        .foregroundStyle(Theme.textPrimary)
                }
            }

            HStack(spacing: Theme.space3) {
                ProgressView()
                    .controlSize(.small)
                    .tint(Theme.accent)
                Text("Enhancing (denoise=\(enableDenoise ? "true" : "false"))...")
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.vertical, Theme.space3)

            cancelButton(action: { skipEnhancement() })
        }
    }

    // MARK: - Step 5: Comparison

    var comparisonView: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            voiceNameHeader

            VStack(alignment: .leading, spacing: Theme.space3) {
                Text("Enhancement Settings")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(Theme.textPrimary)

                HStack {
                    Text("Denoise").font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Toggle("", isOn: $enableDenoise).toggleStyle(.switch).tint(Theme.accent).labelsHidden()
                }

                VStack(alignment: .leading, spacing: Theme.space1) {
                    HStack {
                        Text("RMS Target Level").font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("\(Int(rmsTargetDB)) dB")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(isHeavilyLimited ? Theme.errorFG : Theme.textPrimary)
                    }
                    Slider(value: $rmsTargetDB, in: -30...(-6), step: 1).tint(Theme.accent)
                    HStack {
                        Text("Quieter (-30)").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("Louder (-6)").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    }
                    clipHeadroomLabel
                    Text("Applies to Play B and to synthesis, exactly as it will render (same soft-limiter). Play A stays at the untouched import baseline.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Processing indicator
            if !encodingComplete {
                HStack(spacing: Theme.space3) {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                    Text("Preparing voice for TTS models...")
                        .font(Theme.fontXS).foregroundStyle(Theme.textSecondary)
                }
                .padding(.vertical, Theme.space2)
            }

            // A/B comparison
            HStack(spacing: Theme.space4) {
                VStack(spacing: Theme.space2) {
                    Text("ORIGINAL")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    Button(action: { playOriginal() }) {
                        HStack(spacing: 4) {
                            Image(systemName: isPlayingOriginal ? "stop.fill" : "play.fill")
                                .font(.system(size: 11))
                            Text("Play A")
                                .font(Theme.fontXS)
                        }
                        .foregroundStyle(encodingComplete ? Theme.textPrimary : Theme.textSecondary)
                        .padding(.horizontal, Theme.space4)
                        .padding(.vertical, Theme.space2)
                        .frame(maxWidth: .infinity)
                        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.borderColor, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(!encodingComplete)
                }

                VStack(spacing: Theme.space2) {
                    Text("ENHANCED")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(encodingComplete ? Theme.accent : Theme.textSecondary)
                    Button(action: { playEnhanced() }) {
                        HStack(spacing: 4) {
                            Image(systemName: isPlayingEnhanced ? "stop.fill" : "play.fill")
                                .font(.system(size: 11))
                            Text("Play B")
                                .font(Theme.fontXS)
                        }
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, Theme.space4)
                        .padding(.vertical, Theme.space2)
                        .frame(maxWidth: .infinity)
                        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.accent, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(!encodingComplete)
                }
            }
            .opacity(encodingComplete ? 1.0 : 0.5)

            // Action buttons
            HStack(spacing: Theme.space3) {
                Button(action: { rejectEnhancement() }) {
                    Text("Reject")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.errorFG)
                        .padding(.horizontal, Theme.space3)
                        .padding(.vertical, Theme.space2)
                        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.errorFG.opacity(0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!encodingComplete)

                Button(action: { reEnhance() }) {
                    Text("Re-enhance")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, Theme.space3)
                        .padding(.vertical, Theme.space2)
                        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.borderColor, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!encodingComplete)

                Spacer()

                Button(action: { acceptEnhancement() }) {
                    Text("Accept & Save")
                        .font(Theme.fontSMBold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, Theme.space4)
                        .padding(.vertical, Theme.space2)
                        .background(encodingComplete ? Theme.accent : Color.gray.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                }
                .buttonStyle(.plain)
                .disabled(!encodingComplete)
            }
        }
        .onAppear { loadEnhancedAnalysis() }
    }

    // MARK: - Peak-limiting headroom (WP-VMI-3)

    /// Fraction of the enhanced track the soft-limiter touches at the current slider level. Peak-based "clipping starts at X" is degenerate here — the enhancer normalizes peaks up against full scale, so it read ≈ −16 dB for every voice. The useful metric is how much of the signal a boost drives into the limiter.
    private var limitedFractionNow: Double {
        clipAnalysis?.limitedFraction(
            atGain: VoiceLevel.gainFactor(targetDB: rmsTargetDB)
        ) ?? 0
    }

    private var isHeavilyLimited: Bool { limitedFractionNow > 0.05 }

    /// Tiered guidance under the slider: clean → light limiting → audition-worthy → heavy. Percentages come from the magnitude histogram, so the label updates live as the slider moves.
    @ViewBuilder
    private var clipHeadroomLabel: some View {
        if clipAnalysis != nil {
            let f = limitedFractionNow
            let pct = f < 0.001 ? "<0.1" : String(format: "%.1f", f * 100)
            if f == 0 {
                Text("Clean — the limiter isn't touching anything at this level.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.successFG)
            } else if f <= 0.01 {
                Text("Soft-limiting \(pct)% of peaks — usually inaudible.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.successFG)
            } else if f <= 0.05 {
                Text("Limiting \(pct)% of peaks — audition Play B for squash.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.warningFG)
            } else {
                Text("Heavy limiting (\(pct)% of peaks) — likely audible; back off a few dB.")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.errorFG)
            }
        }
    }

    // MARK: - Enhancement actions

    /// Open the Enhancement Studio for an EXISTING voice (not a fresh import). Sets `savedVoiceID` so `runEnhancement()` and the comparison-screen state machine pick up the right ID, then jumps `importStep` to `.enhancementSettings`. From there the user gets the same screens the new-voice import flow shows:
    /// tweak denoise + RMS → click Enhance → see "Enhancing..." → land on `.comparison` → audition original vs enhanced → accept or reject. Skipping our own polling here is intentional — `pollForCompletion(voiceID:)` already does the right thing inside the modal flow.
    func enterEnhancementStudio(for voiceID: String) {
        savedVoiceID = voiceID
        // Restore the voice's persisted RMS target so the slider shows the same value the user saw last time (and so the unchanged-slider case still re-uses their preferred level).
        if let voice = VoiceManager.shared.voice(for: voiceID) {
            rmsTargetDB = voice.rmsTargetDB ?? -16.0
        }
        encodingComplete = false
        isReEnhanceMode = true
        importStep = .enhancementSettings
    }

    private func runEnhancement() {
        guard let voiceID = savedVoiceID else { return }
        // NOTE: RMS target is intentionally NOT persisted here. We used
        // to call `setRmsTargetDB` at run time, but that wrote the candidate value to the voice catalog BEFORE the user had a chance to accept the enhancement. If they later rejected, the catalog kept the rejected RMS. Persistence now happens ONLY in `acceptEnhancement` — reject is a no-op on the RMS value (it stays whatever the voice had before this run).
        importStep = .enhancing
        encodingComplete = false
        enhancedSamples = nil   // this run writes a fresh enhanced WAV
        clipAnalysis = nil
        onEnhanceVoice?(voiceID, enableDenoise)
        // Poll: show comparison when enhanced WAV exists, then poll for full encoding
        pollForCompletion(voiceID: voiceID)
    }

    private func pollForCompletion(voiceID: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let voice = VoiceManager.shared.voice(for: voiceID)
            let enhancedURL = VoiceManager.shared.enhancedWAVURL(for: voiceID)

            // Show comparison as soon as enhanced WAV exists
            if importStep == .enhancing,
               FileManager.default.fileExists(atPath: enhancedURL.path),
               voice?.isEnhanced == true {
                importStep = .comparison
            }

            // Mark encoding complete when both backends are done. Used by the comparison view's Accept buttons (gated on this).
            if voice?.cachedCodesPath != nil && voice?.pocketTTSKVPath != nil {
                encodingComplete = true
            }

            // Stop polling only once the comparison view is showing AND encoding has completed. The previous code returned early as soon as `encodingComplete` flipped true — which is fine for the new-voice import flow (codes don't exist yet when we start), but fatal for the inline re-enhance path where the voice ALREADY has codes+KV from its earlier import. In that case the very first tick saw encoding-done and returned, never living long enough to see the enhancement complete or transition to .comparison.
            if importStep == .comparison && encodingComplete {
                return
            }

            // Keep polling while still in the enhancement / comparison pipeline.
            if importStep == .enhancing || importStep == .comparison {
                pollForCompletion(voiceID: voiceID)
            }
        }
    }

    func skipEnhancement() {
        guard let voiceID = savedVoiceID else { resetImport(); return }
        onEncodeVoice?(voiceID)
        resetImport()
    }

    private func rejectEnhancement() {
        guard let voiceID = savedVoiceID else { return }
        stopPlayback()

        // Yank any background Fish/Pocket-TTS encode that might be in mid-flight. Without this, those encoders may have already read `isEnhanced=true` + loaded the enhanced WAV's bytes into memory, and would go on to persist rejected-audio codes/KV even though the WAV file gets deleted below. Cancellation is best-effort — long-running MLX inference blocks don't yield — but the Task.isCancelled checks between steps stop us BEFORE writing to disk.
        onCancelEncode?(voiceID)

        if isReEnhanceMode {
            // Re-enhance path: drop just the enhancement WAV + flip `isEnhanced` back to false. The voice itself stays in the catalog — user wanted to redo the enhancement, didn't like it, gets to keep their original voice intact.
            VoiceManager.shared.clearEnhancement(for: voiceID)
            // Re-encode from the (now-current) original WAV. This overwrites any partial codes/KV that the cancelled Task might have written before we could yank it. `onEncodeVoice` is ContentView's clean-encode pipeline; it itself cancels any still-in-flight import Task before launching, so the ordering is guaranteed.
            onEncodeVoice?(voiceID)
        } else {
            // Import-flow reject: the user just imported this voice AND auditioned the enhancement; rejecting scraps the whole voice. Same behavior as before.
            VoiceManager.shared.deleteVoice(id: voiceID)
        }
        resetImport()
    }

    private func reEnhance() {
        stopPlayback()
        encodingComplete = false
        enhancedSamples = nil   // a new enhanced WAV is coming
        clipAnalysis = nil
        importStep = .enhancementSettings
    }

    private func acceptEnhancement() {
        guard let voiceID = savedVoiceID else { return }
        stopPlayback()
        // P1-N1: save the slider value the user settled on. `runEnhancement` deliberately leaves it unsaved, so accepting is what persists it.
        VoiceManager.shared.setRmsTargetDB(rmsTargetDB, for: voiceID)
        // Enhancement already saved — just encode for both backends
        onEncodeVoice?(voiceID)
        resetImport()
    }

    /// Cancel any in-flight enhance/encode work, drop the candidate enhancement, and re-encode the voice from its original WAV. The voice itself stays — it was saved at the naming gate (import flow) or existed already (re-enhance flow). Used when the user closes the sheet mid-enhancement instead of choosing Accept / Reject.
    func abandonEnhancementFlow() {
        guard let voiceID = savedVoiceID else { resetImport(); return }
        onCancelEncode?(voiceID)
        VoiceManager.shared.clearEnhancement(for: voiceID)
        onEncodeVoice?(voiceID)
        resetImport()
    }
}

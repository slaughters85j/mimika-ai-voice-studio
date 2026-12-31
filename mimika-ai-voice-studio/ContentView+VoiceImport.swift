//
//  ContentView+VoiceImport.swift
//  mimika-ai-voice-studio
//
//  Runs one voice import job. Enhances first when the job asks for it, encodes for Fish, bakes for Pocket TTS, and announces a plain encode when it finishes.

import SwiftUI

extension ContentView {

    // MARK: - Voice import pipeline (WP-VMI-1)

    /// Runs ONE voice's import pipeline — the executor for `voiceImportQueue`. Enhance jobs run LavaSR first; both kinds then share the encode steps (Fish codec encode + Pocket-TTS KV bake). Cancellation is cooperative: the queue cancels this Task and the `Task.isCancelled` checks between steps stop us BEFORE writing rejected-audio artifacts to disk.
    func runVoiceImportJob(_ job: VoiceImportQueue.Job) async {
        let voiceID = job.voiceID

        // Step 1 (enhance jobs only): LavaSR enhancement.
        if case .enhanceThenEncode(let denoise) = job.kind {
            if Task.isCancelled { return }
            let enhancer = VoiceEnhancer.shared
            // Pass the ULUNAS denoiser .mlpackage URL if installed; soft-fallback to BWE+LR-merge only when nil. The pipeline gates `denoise:` on both the URL being present AND the user's toggle being on.
            let denoiserURL = ModelPaths.lavasrDenoiserMLPackage()
            await enhancer.bootstrapIfNeeded(denoiserMLPackageURL: denoiserURL)
            if Task.isCancelled { return }
            guard let wavURL = VoiceManager.shared.wavURL(for: voiceID) else { return }
            let outURL = VoiceManager.shared.enhancedWAVURL(for: voiceID)
            do {
                try await enhancer.enhance(
                    inputURL: wavURL,
                    outputURL: outURL,
                    denoise: denoise
                )
                VoiceManager.shared.setEnhanced(for: voiceID)
            } catch {
                print("[VoiceEnhancer] enhance failed: \(error)")
            }
        }

        // Step 2: Fish codec encode (bootstrap lazily if needed).
        if Task.isCancelled { return }
        if let fish = appState.fishEngine {
            await appState.bootstrapFishIfNeeded()
            if Task.isCancelled { return }
            do {
                try await fish.encodeVoice(voiceID: voiceID)
                print("[ContentView] Fish encode complete for \(voiceID)")
            } catch {
                print("[ContentView] Fish encode failed: \(error)")
            }
        }

        // Step 3: Pocket-TTS KV bake. Prefers the enhanced WAV when the voice is flagged enhanced and the file exists.
        if Task.isCancelled { return }
        let pttsEncoder = PocketTTSVoiceEncoder.shared
        await pttsEncoder.bootstrap()
        if Task.isCancelled { return }
        let pttsWAV: URL? = {
            let voice = VoiceManager.shared.voice(for: voiceID)
            if voice?.isEnhanced == true {
                let enhanced = VoiceManager.shared.enhancedWAVURL(for: voiceID)
                if FileManager.default.fileExists(atPath: enhanced.path) { return enhanced }
            }
            return VoiceManager.shared.wavURL(for: voiceID)
        }()
        if let wavURL = pttsWAV {
            let kvDir = VoiceManager.shared.codesDir()
            let kvURL = kvDir.appendingPathComponent("\(voiceID)_kv.safetensors")
            do {
                try await pttsEncoder.encodeVoice(wavURL: wavURL, outputURL: kvURL)
                VoiceManager.shared.setPocketTTSKVPath(kvURL.path, for: voiceID)
                print("[ContentView] Pocket-TTS KV bake complete for \(voiceID)")
            } catch {
                print("[ContentView] Pocket-TTS KV bake failed: \(error)")
            }
        }

        if Task.isCancelled { return }
        // Toast only for encode jobs. An enhanceThenEncode job completes while the user is still auditioning in the comparison view (its encode must finish before Accept/Play enable), so toasting there announced a voice that hadn't been accepted yet. Every FINAL path — plain import, Accept & Save, skip, reject-re-encode, orphan adoption — enqueues an .encode job, which toasts.
        if job.kind == .encode {
            let voiceName = VoiceManager.shared.voice(for: voiceID)?.name ?? "Voice"
            showVoiceReadyToast(voiceName)
        }
        print("[ContentView] import pipeline complete for \(voiceID)")
    }

    private func showVoiceReadyToast(_ name: String) {
        appState.toastMessage = "\"\(name)\" is ready for synthesis"
        Task {
            try? await Task.sleep(for: .seconds(4))
            appState.toastMessage = nil
        }
    }
}

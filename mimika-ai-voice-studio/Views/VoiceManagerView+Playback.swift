//
//  VoiceManagerView+Playback.swift
//  mimika-ai-voice-studio
//
//  Audio previews for the comparison step and the recovery list, plus the enhanced track analysis behind the comparison step.

import AVFoundation
import SwiftUI

extension VoiceManagerView {

    // MARK: - Enhanced track analysis

    /// Cache the enhanced WAV's samples (drives the gained Play B preview) and its magnitude histogram (drives the limiting readout). Re-runs whenever the comparison screen appears; cleared on reset/re-enhance.
    func loadEnhancedAnalysis() {
        guard let voiceID = savedVoiceID else { return }
        let url = VoiceManager.shared.enhancedWAVURL(for: voiceID)
        guard FileManager.default.fileExists(atPath: url.path),
              let loaded = Self.loadMonoSamples(at: url) else {
            enhancedSamples = nil
            clipAnalysis = nil
            return
        }
        enhancedSamples = loaded.samples
        enhancedSampleRate = loaded.sampleRate
        clipAnalysis = ClipHeadroom(samples: loaded.samples)
    }

    /// Read a mono WAV fully into memory. Comparison-screen support only (reference clips are ≤ 30 s); returns nil on any read failure.
    private static func loadMonoSamples(at url: URL) -> (samples: [Float], sampleRate: Int)? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let count = AVAudioFrameCount(file.length)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              (try? file.read(into: buffer)) != nil,
              let channel = buffer.floatChannelData?[0] else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return (samples, Int(format.sampleRate))
    }

    // MARK: - Audio playback

    func playOriginal() {
        guard let voiceID = savedVoiceID,
              let url = VoiceManager.shared.wavURL(for: voiceID) else { return }
        togglePlayback(url: url, isOriginal: true)
    }

    /// Play B renders the enhanced track through the CURRENT slider gain with the same hard clamp synthesis uses (`VoiceLevel.applyGain`), so the preview — including audible clipping — is exactly what the voice will sound like at this level. Play A deliberately stays at the untouched import baseline for comparison.
    func playEnhanced() {
        guard let voiceID = savedVoiceID else { return }
        let url = VoiceManager.shared.enhancedWAVURL(for: voiceID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        let gain = VoiceLevel.gainFactor(targetDB: rmsTargetDB)
        if gain == 1.0 {
            togglePlayback(url: url, isOriginal: false)
            return
        }
        if enhancedSamples == nil { loadEnhancedAnalysis() }
        guard let samples = enhancedSamples else {
            // Analysis load failed — fall back to the ungained file.
            togglePlayback(url: url, isOriginal: false)
            return
        }
        let gained = VoiceLevel.applyGain(samples, gain: gain)
        let previewURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("enhance-preview-\(voiceID).wav")
        do {
            try WAVEncoder.write(samples: gained, to: previewURL, sampleRate: enhancedSampleRate)
        } catch {
            print("[VoiceManager] gained preview write failed: \(error)")
            togglePlayback(url: url, isOriginal: false)
            return
        }
        togglePlayback(url: previewURL, isOriginal: false)
    }

    /// Preview an un-adopted orphan's WAV so the user can tell which recording it is before naming + adopting. Same 8 s preview cap as the comparison players; the identity check on the auto-stop keeps an earlier row's timer from cutting off a newer preview.
    func playOrphan(_ orphan: OrphanedVoice) {
        if playingOrphanID == orphan.id {
            stopPlayback()
            return
        }
        stopPlayback()
        let url = VoiceManager.shared.orphanWAVURL(id: orphan.id)
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            audioPlayer = player
            player.play()
            playingOrphanID = orphan.id
            let clipDuration = min(player.duration, previewDuration)
            DispatchQueue.main.asyncAfter(deadline: .now() + clipDuration) {
                if audioPlayer === player { stopPlayback() }
            }
        } catch {
            print("[VoiceManager] orphan preview failed: \(error)")
        }
    }

    private func togglePlayback(url: URL, isOriginal: Bool) {
        if audioPlayer?.isPlaying == true {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.play()
            if isOriginal { isPlayingOriginal = true } else { isPlayingEnhanced = true }
            // Auto-stop after preview duration (don't play the full 30s clip)
            let clipDuration = min(audioPlayer?.duration ?? 0, previewDuration)
            DispatchQueue.main.asyncAfter(deadline: .now() + clipDuration) {
                stopPlayback()
            }
        } catch {
            print("[VoiceManager] playback failed: \(error)")
        }
    }

    func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        isPlayingOriginal = false
        isPlayingEnhanced = false
        playingOrphanID = nil
    }
}

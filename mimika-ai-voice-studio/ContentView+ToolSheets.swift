//
//  ContentView+ToolSheets.swift
//  mimika-ai-voice-studio
//
//  The Voice Changer and Speaker Isolator sheets, with their view models built fresh each time a sheet opens.

import SwiftUI

extension ContentView {

    // MARK: - Voice Changer sheet body

    /// Builds the Voice Changer sheet against the currently-active engine. The VM is rebuilt on each presentation so a backend swap between opens (Pocket-TTS ↔ Fish) picks up the right engine without a stale capture. Falls back to a tiny loading placeholder if the engine hasn't bootstrapped yet — the ⌥⌘V menu shortcut can fire before launch finishes since it's not gated by the tabs' readyView guard.
    @ViewBuilder
    var voiceChangerSheetBody: some View {
        if appState.engine != nil {
            // Lazily create the VM on first sheet open and cache for the lifetime of the sheet. The cache write to `@State` is deferred to the next runloop tick so SwiftUI's "modifying state during view update" diagnostic stays quiet — the inline `?? { …; voiceChangerVM = new; return new }()` form mutates @State while the body is still being evaluated, which is undefined behavior per SwiftUI. Kept as an IIFE-typed `let` so ViewBuilder accepts it as a single declaration; an open `if let / else { … }` would leak `Void` into the view-building chain.
            let vm: VoiceChangerViewModel = {
                if let existing = voiceChangerVM { return existing }
                let new = VoiceChangerViewModel(engine: appState.activeEngine)
                DispatchQueue.main.async {
                    if voiceChangerVM == nil { voiceChangerVM = new }
                }
                return new
            }()
            VoiceChangerSheet(
                isPresented: $appState.showsVoiceChanger,
                viewModel: vm,
                voices: voices,
                chatSettings: $appState.chatSettings
            )
            .onDisappear { voiceChangerVM = nil }
        } else {
            VStack(spacing: Theme.space3) {
                ProgressView().controlSize(.large).tint(Theme.accent)
                Text("Loading TTS engine…")
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(width: 540, height: 200)
            .background(Theme.bgPrimary)
        }
    }

    // MARK: - Speaker Isolator sheet body

    /// Builds the Speaker Isolator sheet against the currently-active engine. Rebuilt per presentation (same pattern as Voice Changer) so a backend swap picks up the right engine. Falls back to a loading placeholder if the engine hasn't bootstrapped yet (the ⌥⌘I shortcut can fire from any tab before launch finishes).
    @ViewBuilder
    var speakerIsolatorSheetBody: some View {
        if appState.engine != nil {
            // Lazily create the VM on first sheet open and cache for the lifetime of the sheet. The cache write to `@State` is deferred to the next runloop tick so SwiftUI's "modifying state during view update" diagnostic stays quiet — see the matching block in voiceChangerSheetBody for the full rationale. Kept as an IIFE-typed `let` so ViewBuilder accepts it as a single declaration.
            //
            // Phase 7: wire up the HTDemucs source separator at the EXPECTED install path (not the existence-checked `modelFolderURL`) so the VM always has `hasSourceSeparator == true` and the toggle is visible. The separator's own `isModelDownloaded()` probes the path at gate time, so an un-installed model still soft-falls back to v1 with the banner — no need to delay separator construction until after a download.
            let vm: SpeakerIsolatorViewModel = {
                if let existing = speakerIsolatorVM { return existing }
                let demucsPath = DemucsModelManager.shared
                    .expectedModelFolderURL(for: .htdemucs)
                let separator = DemucsSourceSeparator(
                    variant: .htdemucs,
                    modelFolderURL: demucsPath
                )
                let new = SpeakerIsolatorViewModel(
                    engine: appState.activeEngine,
                    sourceSeparator: separator
                )
                DispatchQueue.main.async {
                    if speakerIsolatorVM == nil { speakerIsolatorVM = new }
                }
                return new
            }()
            SpeakerIsolatorSheet(
                isPresented: $appState.showsSpeakerIsolator,
                viewModel: vm,
                voices: voices,
                demucsModelManager: DemucsModelManager.shared,
                chatSettings: $appState.chatSettings
            )
            .onDisappear { speakerIsolatorVM = nil }
        } else {
            VStack(spacing: Theme.space3) {
                ProgressView().controlSize(.large).tint(Theme.accent)
                Text("Loading TTS engine…")
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(width: 540, height: 200)
            .background(Theme.bgPrimary)
        }
    }
}

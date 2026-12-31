//
//  ContentView.swift
//  mimika-ai-voice-studio
//

import SwiftData
import SwiftUI

struct ContentView: View {
    @Bindable var appState: AppState
    @Environment(\.modelContext) var modelContext

    // View models — created lazily once the engine + player are ready.
    @State var singleVM: SingleVoiceViewModel?
    @State var multiVM: MultiTalkViewModel?
    @State private var historyVM = HistoryViewModel()
    @State var chatVM: ChatViewModel?
    @State var ensembleVM: EnsembleViewModel?
    /// Lives here, not in ChatView, so the selected thread and the sidebar's collapsed state survive a trip to another tab — ChatView is destroyed whenever the user leaves Chat.
    @State private var threadBrowser = ChatThreadBrowser()
    @State var voiceChangerVM: VoiceChangerViewModel?
    @State var speakerIsolatorVM: SpeakerIsolatorViewModel?

    /// Serial FIFO queue for voice import / enhance / encode work (WP-VMI-1). Jobs for different voices run one at a time in import order, so rapid back-to-back imports all complete — the previous single-slot Task cancelled the prior voice's encode on every new import. Per-voice cancellation covers the reject-enhancement path (see `rejectEnhancement` in `VoiceManagerView`): without it, the still-running Fish encode + Pocket-TTS KV bake would load the (already-deleted) enhanced WAV into memory and persist rejected-audio codes/KV. Created in `.onAppear` (the executor needs `appState`, which property initializers can't reach).
    @State private var voiceImportQueue: VoiceImportQueue?

    @State var voices: [BundledVoice] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            TabBar(selected: $appState.selectedTab)

            Group {
                switch appState.engineStatus {
                case .loading:
                    loadingView
                case .needsModelDownload:
                    // Phase 8 — fresh install with no bundled mlpackages. Block the main UI until the user taps Start in the first-launch sheet and the download completes. After completion the view calls `appState.bootstrapIfNeeded()` again, which flips engineStatus to .ready and we route to `readyView` on the next render.
                    FirstLaunchSetupView(
                        manager: BundledMLModelManager.shared,
                        onSetupComplete: { await appState.bootstrapIfNeeded() }
                    )
                case let .failed(msg):
                    failureView(msg)
                case .ready:
                    readyView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bgPrimary)
        .frame(
            minWidth: Theme.windowMinWidth,
            idealWidth: Theme.windowDefaultWidth,
            minHeight: Theme.windowMinHeight,
            idealHeight: Theme.windowDefaultHeight
        )
        .onAppear {
            // Hand the SwiftData context to AppState first — downstream consumers (ChatViewModel, ScriptGenerator) read endpoint baseURL via `appState.currentEndpointBaseURL`, which needs the context to fetch the row.
            appState.modelContext = modelContext
            // First-launch migration of LLM endpoint + system prompts off UserDefaults into SwiftData. Idempotent — `loadOrSeed*` is a no-op once rows exist.
            migrateChatSettingsIntoSwiftDataIfNeeded()
            // Window re-creation guard: `appState` (and thus the engine + `.ready` status) survives a window close, but this view's `@State` view models do not. On a reopened window the status is already `.ready`, so `.onChange(of:engineStatus)` never fires and the VMs would stay nil — leaving `readyView` stuck on its `loadingView` fallback. Spin them up here too; the method is idempotent so this is safe on cold launch.
            if case .ready = appState.engineStatus { spinUpViewModels() }
            if voiceImportQueue == nil {
                voiceImportQueue = VoiceImportQueue(
                    executor: { job in await runVoiceImportJob(job) },
                    onDrain: {
                        // Unload Fish once per drained batch (loaded only for codec encoding) — not once per voice like the old per-pipeline unload.
                        if appState.chatSettings.activeBackend != .fishSpeech {
                            await appState.fishEngine?.unload()
                            print("[ContentView] voice-import queue drained — Fish unloaded")
                        }
                    }
                )
            }
        }
        .onChange(of: appState.engineStatus) { _, newStatus in
            if case .ready = newStatus { spinUpViewModels() }
        }
        .onChange(of: appState.chatSettings.fishParams) { _, _ in
            // Fish sliders (Temperature / Top P / Top K) live in `BackendSelector` and mutate `fishParams` directly via @Binding; none of the existing save triggers (sheet dismissal, backend toggle) fire while the user drags, so without this the values reset to defaults on relaunch. `FishGenParams` is Equatable, so .onChange fires only when the struct actually changes.
            SettingsStore.save(appState.chatSettings)
        }
        .onChange(of: appState.chatSettings.activeBackend) { _, newBackend in
            SettingsStore.save(appState.chatSettings)
            // Reset voice selection to avoid picker tag mismatch
            if newBackend == .fishSpeech {
                singleVM?.selectedVoiceID = "fish-default"
            } else if let firstVoice = voices.first {
                singleVM?.selectedVoiceID = firstVoice.id
            }
            // Multi-Talk: one VM call owns the whole reconciliation (tag-protection ordering, remap, display-mode sync, and the defer-while-synthesizing rule) — see syncToBackend in MultiTalkViewModel+BackendSync.swift.
            multiVM?.syncToBackend(newBackend)
            let engine = appState.activeEngine
            singleVM?.setEngine(engine)
            multiVM?.setEngine(engine)
            print("[Backend] switched to \(newBackend.displayName)")
            if newBackend == .fishSpeech {
                Task {
                    await appState.bootstrapFishIfNeeded()
                    let fish = appState.activeEngine
                    singleVM?.setEngine(fish)
                    multiVM?.setEngine(fish)
                    print("[Backend] Fish bootstrap complete — engine is now \(type(of: fish))")
                }
            } else {
                // Switching away from Fish — unload to free memory (~6-7 GB)
                Task {
                    await appState.fishEngine?.unload()
                }
            }
        }
        // App-wide settings (Local LLM endpoint + Pocket-TTS Tuning). Reachable from the global header gear icon and from Cmd+,.
        .sheet(isPresented: $appState.showsAppSettings) {
            AppSettingsView(
                isPresented: $appState.showsAppSettings,
                settings: $appState.chatSettings,
                chunkBudget: $appState.pocketTTSChunkBudget,
                endpoint: AppDataStore.loadOrSeedEndpoint(
                    modelContext,
                    fallbackBaseURL: appState.chatSettings.baseURL
                ),
                onSave: { newSettings, endpointBaseURL in
                    do {
                        try appState.applyChatConfiguration(
                            newSettings,
                            endpointBaseURL: endpointBaseURL
                        )
                        chatVM?.settings = appState.chatSettings
                        LoginItem.setEnabled(newSettings.launchAtLogin)
                        Task { await chatVM?.checkConnection() }
                    } catch {
                        appState.toastMessage = "Could not save the LLM endpoint: \(error)"
                    }
                }
            )
        }
        // Read-Aloud onboarding — shown once right after the feature is enabled.
        .sheet(isPresented: $appState.showsReadAloudOnboarding) {
            ReadAloudOnboardingView(onClose: { appState.showsReadAloudOnboarding = false })
        }
        .onChange(of: appState.chatSettings.readAloudEnabled) { wasEnabled, isEnabled in
            // Surface the setup guide when Read Aloud is turned ON. Delay so the App Settings sheet finishes dismissing before this one presents.
            guard isEnabled, !wasEnabled else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                appState.showsReadAloudOnboarding = true
            }
        }
        // Chat-scoped settings (TTS voice + chat system prompt). Reachable only from the Chat tab's own gear button.
        .sheet(isPresented: $appState.showsChatSettings) {
            ChatSettingsView(
                isPresented: $appState.showsChatSettings,
                settings: $appState.chatSettings,
                voices: voices,
                onSave: { newSettings in
                    SettingsStore.save(newSettings)
                    chatVM?.settings = newSettings
                }
            )
        }
        .sheet(isPresented: $appState.showsVoiceChanger) {
            voiceChangerSheetBody
        }
        .sheet(isPresented: $appState.showsSpeakerIsolator) {
            speakerIsolatorSheetBody
        }
        .sheet(isPresented: $appState.showsVoiceManager) {
            VoiceManagerView(
                isPresented: $appState.showsVoiceManager,
                onEncodeVoice: { voiceID in
                    voiceImportQueue?.enqueueEncode(voiceID: voiceID)
                },
                onEnhanceVoice: { voiceID, enableDenoise in
                    // Enqueueing supersedes any pending/active job for the SAME voice (double-click Enhance, reject-then-re-encode) while other voices keep their place.
                    voiceImportQueue?.enqueueEnhance(voiceID: voiceID, denoise: enableDenoise)
                },
                onCancelEncode: { voiceID in
                    // Reject-enhancement path in VoiceManagerView calls this so we can yank any background Fish/Pocket-TTS encoding before it persists rejected-audio codes/KV. Per-voice: other queued imports are unaffected.
                    voiceImportQueue?.cancel(voiceID: voiceID)
                },
                makeIsolatorVM: {
                    // Voice-from-video (WP-VMI-2): a dedicated isolator VM per extraction. Same construction as the Speaker Isolator sheet's; nil while the engine is loading (activeEngine force-unwraps the pocket engine).
                    guard appState.engine != nil else { return nil }
                    let demucsPath = DemucsModelManager.shared
                        .expectedModelFolderURL(for: .htdemucs)
                    return SpeakerIsolatorViewModel(
                        engine: appState.activeEngine,
                        sourceSeparator: DemucsSourceSeparator(
                            variant: .htdemucs,
                            modelFolderURL: demucsPath
                        )
                    )
                }
            )
        }
        .overlay(alignment: .top) {
            if let message = appState.toastMessage {
                toastBanner(message)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, Theme.space4)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: appState.toastMessage)
    }

    // MARK: - Header (drag region + title)

    private var header: some View {
        ZStack {
            // Centered title — sits in the full header width so the trailing controls (the wider Voice Manager badge) don't shove it off-center.
            VStack(spacing: 2) {
                Text("Mimika")
                    .font(Theme.font2XL)
                    .foregroundStyle(Theme.textPrimary)
                Text("High-quality text-to-speech that runs on your CPU")
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textSecondary)
            }

            // Trailing controls, floated to the right over the centered title.
            HStack(spacing: Theme.space3) {
                // Renders nothing unless the App Store is ahead of this build. It still has to be in the hierarchy at all times — it owns the `.task` that runs the throttled check.
                UpdateAvailableBadge()

                Button(action: { appState.showsVoiceManager = true }) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 12))
                        Text("Voice Manager")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Theme.successFGDark)
                    .padding(.horizontal, Theme.space3)
                    .padding(.vertical, 5)
                    .background(Capsule().stroke(Theme.successFGDark, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Voice Manager")
                .accessibilityIdentifier("header.voiceManagerButton")

                // Global app-settings button. Reaches LLM endpoint + Pocket-TTS tuning from any tab. The Chat tab has its own (chat-only) gear button inside its header.
                Button(action: { appState.showsAppSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("App Settings")
                .accessibilityIdentifier("header.appSettingsButton")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, Theme.space4)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.space4)
        .padding(.bottom, Theme.space3)
        .background(Theme.bgPrimary)
    }

    // MARK: - Loading / failure

    private var loadingView: some View {
        VStack(spacing: Theme.space4) {
            ProgressView().controlSize(.large).tint(Theme.accent)
            Text("Loading Core ML models…")
                .font(Theme.fontSM)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func failureView(_ msg: String) -> some View {
        VStack(spacing: Theme.space3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundStyle(Theme.errorFG)
            Text("Engine failed to load")
                .font(Theme.fontLG)
                .foregroundStyle(Theme.textPrimary)
            Text(msg)
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.space6)
        }
    }

    // MARK: - Ready

    @ViewBuilder
    private var readyView: some View {
        if let singleVM, let multiVM, let chatVM, let ensembleVM {
            switch appState.selectedTab {
            case .single:
                SingleVoiceView(
                    viewModel: singleVM,
                    voices: voices,
                    pendingReuse: $appState.pendingReuse,
                    chatSettings: $appState.chatSettings,
                    showsVoiceChanger: $appState.showsVoiceChanger
                )
            case .multi:
                MultiTalkView(
                    viewModel: multiVM,
                    appState: appState,
                    voices: voices,
                    pendingReuse: $appState.pendingReuse,
                    chatSettings: $appState.chatSettings,
                    showsSpeakerIsolator: $appState.showsSpeakerIsolator
                )
            case .history:
                HistoryView(
                    viewModel: historyVM,
                    voices: voices,
                    onReuse: { payload in appState.queueReuse(payload) }
                )
            case .chat:
                ChatView(
                    viewModel: chatVM,
                    ensembleViewModel: ensembleVM,
                    threadBrowser: threadBrowser,
                    subMode: $appState.chatSubMode,
                    player: appState.player!,
                    voices: voices,
                    appState: appState,
                    onOpenSettings: { appState.showsChatSettings = true },
                    onOpenInMultiTalk: { payload in appState.queueReuse(payload) }
                )
            }
        } else {
            loadingView
        }
    }

    // MARK: - Toast

    private func toastBanner(_ message: String) -> some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Theme.successFG)
            Text(message)
                .font(Theme.fontSM)
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, Theme.space4)
        .padding(.vertical, Theme.space3)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

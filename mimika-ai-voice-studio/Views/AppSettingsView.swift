//
//  AppSettingsView.swift
//  mimika-ai-voice-studio
//
//  App-wide settings reachable from any tab via the gear icon in the global header (next to the Voice Manager) or via Cmd+,. Contains configuration that applies across tabs:
//
//    * Local LLM endpoint base URL + model. Drives the AI Writer in Single Voice and Multi-Talk *and* the Chat tab — was previously locked inside the Chat settings sheet, which made no sense as those features moved out of Chat-only territory.
//    * Pocket-TTS chunk-budget slider. Affects every synthesize call in Single Voice, Multi-Talk, and Chat.
//
//  Chat-scoped fields (voice for chat replies, chat system prompt) live in ChatSettingsView, reachable only from the Chat tab's own gear icon.

import AppKit
import SwiftData
import SwiftUI

struct AppSettingsView: View {
    @Binding var isPresented: Bool
    @Binding var settings: ChatSettings
    /// Two-way binding to AppState's `pocketTTSChunkBudget`, written only by Done. The slider edits `workingChunkBudget` instead, because writing straight through made this the one control in the sheet that Cancel could not undo.
    @Binding var chunkBudget: Int
    /// The SwiftData endpoint row holding `baseURL`. We don't `@Bindable` it directly — the view keeps a snapshot in `workingBaseURL` so Cancel can discard edits, matching the rest of the Done/Cancel UX. Done writes back to `endpoint.baseURL`.
    let endpoint: LocalLLMEndpoint
    let onSave: (ChatSettings, String) -> Void

    @State var workingCopy: ChatSettings
    @State var workingBaseURL: String
    /// Slider-side snapshot of `chunkBudget`, committed by Done and dropped by Cancel.
    @State private var workingChunkBudget: Int
    /// Downloaded / catalog models for the picker (may include unloaded).
    @State var availableModels: [String] = []
    /// Currently loaded/serving ids (for ✓ markers + connection truth).
    @State var loadedModels: [String] = []
    @State var modelLoadError: String? = nil
    @State var modelLoadStatus: ModelLoadStatus = .idle
    /// Bumps when the user picks a new model so a slower prior load is abandoned.
    @State var modelLoadGeneration: Int = 0
    /// When true, programmatic model assignment (refresh) must not trigger load.
    @State var suppressModelAutoLoad = false
    @State var probeState: ProbeState = .idle
    @State private var personaConfig = PersonaProviderStore.load()
    /// Claude key edits staged for Done (MAVS-52). The saved key itself is never loaded into the UI — only its hint.
    @State private var newAnthropicKey = ""
    @State private var newAnthropicKeyVerified = false
    @State private var removeSavedAnthropicKey = false
    private let savedAnthropicKeyHint = PersonaProviderStore.keyHint(PersonaProviderStore.anthropicAPIKey())

    init(
        isPresented: Binding<Bool>,
        settings: Binding<ChatSettings>,
        chunkBudget: Binding<Int>,
        endpoint: LocalLLMEndpoint,
        onSave: @escaping (ChatSettings, String) -> Void
    ) {
        self._isPresented = isPresented
        self._settings = settings
        self._chunkBudget = chunkBudget
        self.endpoint = endpoint
        self.onSave = onSave
        self._workingCopy = State(initialValue: settings.wrappedValue)
        self._workingBaseURL = State(initialValue: endpoint.baseURL)
        self._workingChunkBudget = State(initialValue: chunkBudget.wrappedValue)
    }

    enum ProbeState: Equatable {
        case idle
        case probing
        case ok(String)
        case fail(String)
    }

    /// In-flight / result of loading a picker selection into LM Studio.
    enum ModelLoadStatus: Equatable {
        case idle
        case loading(String)
        case verifying(String)
        case loaded(String)
        case failed(String, reason: String)

        var isBusy: Bool {
            switch self {
            case .loading, .verifying: return true
            default: return false
            }
        }
    }

    var body: some View {
        ModalContainer(title: "App Settings", onClose: cancel) {
            VStack(alignment: .leading, spacing: Theme.space4) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: Theme.space4) {
                        lmStudioSection
                        CapabilityOverrideSettingsSection(
                            settings: $workingCopy,
                            endpoint: workingBaseURL
                        )
                        Divider().background(Theme.borderColor)
                        ClaudeSettingsSection(
                            config: $personaConfig,
                            newKey: $newAnthropicKey,
                            removeSavedKey: $removeSavedAnthropicKey,
                            newKeyVerified: $newAnthropicKeyVerified,
                            savedKeyHint: savedAnthropicKeyHint
                        )
                        Divider().background(Theme.borderColor)
                        pocketTTSTuningSection
                        Divider().background(Theme.borderColor)
                        readAloudSection
                        Divider().background(Theme.borderColor)
                        AppInformationSection()
                    }
                }
                .frame(maxHeight: maxBodyHeight)
                Divider().background(Theme.borderColor)
                actions
            }
            .frame(maxWidth: 560)
        }
        .task { await loadModels() }
        .onChange(of: workingCopy.model) { _, newModel in
            guard !suppressModelAutoLoad else { return }
            let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            // Already live — don't re-hit the load API.
            if loadedModels.contains(where: { idsRoughlyMatch($0, trimmed) }) {
                modelLoadStatus = .loaded(trimmed)
                modelLoadError = nil
                return
            }
            Task { await loadSelectedModel(userPicked: trimmed) }
        }
    }

    /// Cap the scrolling body so the whole sheet fits the screen it opens on. A macOS sheet sizes itself to its content, and this settings stack is taller than a MacBook Air's usable height, so with no cap the sheet grew past the top and bottom of the screen and Cancel/Done became unreachable. The reserve covers the pinned header, the pinned action row, and a margin off the screen edges. Below the cap the sheet still sizes to its content, so a large display is unaffected.
    private var maxBodyHeight: CGFloat {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 900
        return max(320, visibleHeight - 200)
    }

    // MARK: - Sections

    private var pocketTTSTuningSection: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            Text("Synthesis Tuning")
                .font(Theme.fontSMBold)
                .foregroundStyle(Theme.textPrimary)
            Text("Lower the chunk budget if you hear distortion on long sentences or packed multi-sentence chunks. Smaller chunks reduce AR-error accumulation per chunk at the cost of more chunk-boundary resets. 50 matches the Python reference (fp32); 30 is a safer starting point for our fp16 model.")
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.space3) {
                Text("Chunk budget")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 110, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(workingChunkBudget) },
                        set: { workingChunkBudget = Int($0.rounded()) }
                    ),
                    in: 15...50,
                    step: 1
                )
                .accessibilityIdentifier("appSettings.chunkBudgetSlider")

                Text("\(workingChunkBudget) tok")
                    .font(Theme.fontXS.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 56, alignment: .trailing)
                    .monospacedDigit()

                Button(action: { workingChunkBudget = 50 }) {
                    Text("Reset")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .help("Reset chunk budget to Python reference default (50)")
            }
        }
    }

    private var readAloudSection: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            Text("Read Aloud & Menu Bar")
                .font(Theme.fontSMBold)
                .foregroundStyle(Theme.textPrimary)
            Text("Adds a menu-bar voice picker and a system “Read Selection Aloud” service. Select text in any app, then right-click → Services — or assign a shortcut in System Settings → Keyboard Shortcuts → Services. Reads aloud with mimika’s on-device engine.")
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Enable Read Aloud + menu bar", isOn: $workingCopy.readAloudEnabled)
                .font(Theme.fontSM)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityIdentifier("appSettings.readAloudEnabled")

            if workingCopy.readAloudEnabled {
                HStack {
                    Text("Voice").font(Theme.fontXS).foregroundStyle(Theme.textSecondary).frame(width: 90, alignment: .leading)
                    Picker("", selection: $workingCopy.readAloudVoiceID) {
                        VoicePickerFallback.unavailableTag(
                            selection: workingCopy.readAloudVoiceID,
                            isKnown: readAloudVoiceOptions.contains { $0.id == workingCopy.readAloudVoiceID }
                        )
                        ForEach(readAloudVoiceOptions, id: \.id) { opt in
                            Text(opt.name).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("appSettings.readAloudVoice")
                }
                Toggle("Keep mimika in the menu bar at login", isOn: $workingCopy.launchAtLogin)
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textPrimary)
            }
        }
    }

    /// Stock + imported Pocket-TTS voices for the read-aloud picker (mirrors the menu-bar list).
    private var readAloudVoiceOptions: [(id: String, name: String)] {
        let stock = BundledVoice.stockIDs.sorted().map {
            (id: $0, name: BundledVoice(predefined: $0).name)
        }
        let imported = VoiceManager.shared.voices
            .filter { $0.pocketTTSKVPath != nil }
            .map { (id: "imported:\($0.id)", name: $0.isEnhanced ? "✨ \($0.name)" : $0.name) }
        return stock + imported
    }

    private var actions: some View {
        HStack {
            Spacer()
            Button(action: cancel) {
                Text("Cancel")
                    .font(Theme.fontSM)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
            }
            .buttonStyle(.plain)

            Button(action: saveAndClose) {
                Text("Done")
                    .font(Theme.fontSMBold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, Theme.space4)
                    .padding(.vertical, Theme.space2)
                    .background(Theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("appSettings.doneButton")
        }
    }

    // MARK: - Actions

    private func cancel() {
        isPresented = false
    }

    /// Save and close, with no side effect beyond that. Done used to start a model load and block dismissal on it for up to two minutes, which is the wrong job for a button the user reaches for after changing an unrelated setting. Loading a model is now only ever something the user asks for: the picker loads on a change, and the status row's Load button covers a pick that is already correct but not running. Nothing is stranded by this, because a completion request against an unloaded model makes LM Studio load it anyway — `LocalLLMClient` gives those requests a 300 s timeout for exactly that reason.
    private func saveAndClose() {
        onSave(workingCopy, workingBaseURL)
        chunkBudget = workingChunkBudget
        PersonaProviderStore.save(personaConfig)
        // A pasted key is stored only once it has passed the check against the chosen model; an unverified one is dropped, never saved.
        if newAnthropicKeyVerified {
            PersonaProviderStore.setAnthropicAPIKey(newAnthropicKey)
        } else if removeSavedAnthropicKey {
            PersonaProviderStore.removeAnthropicAPIKey()
        }
        isPresented = false
    }
}

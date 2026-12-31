//
//  EnsembleViewModel+Connection.swift
//  mimika-ai-voice-studio
//
//  The one second connection poll, the Claude connection state, and Vision support.

import Foundation

extension EnsembleViewModel {

    // MARK: - Connection

    /// 1s poll of serving models; UI only updates when state actually changes.
    func startHealthChecks() {
        guard healthCheckTask == nil else { return }
        // Parse the 19 MB Qwen tokenizer off-main before Compact first opens.
        QwenTokenEstimator.prewarm()
        healthCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkConnection()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Stop the poll when the Ensemble surface leaves the screen. This view model lives for the whole process, so without it one visit to Ensemble left two requests a second running for days, menu-bar idle included (MAVS-33). A run still in progress keeps the last known connection state; the next `startHealthChecks()` refreshes it.
    func stopHealthChecks() {
        healthCheckTask?.cancel()
        healthCheckTask = nil
    }

    func checkConnection() async {
        let provider = PersonaProviderStore.load()
        if provider.usesClaudeForConversations {
            applyClaudeConnectionState(provider)
            return
        }
        do {
            let client = makeLocalClient()
            // Loaded/serving only — LM Studio catalog entries must not light the pill.
            let models = try await client.listServingModels()
            if availableModels != models {
                availableModels = models
            }
            guard !models.isEmpty else {
                setConnectionStateIfChanged(.disconnected(reason: "no model loaded"))
                return
            }
            // Report the model that will ACTUALLY serve the request: the app-level preference if the endpoint serves it, else the loaded model. This is what makes the pill self-heal when the user swaps models in LM Studio.
            let saved = appState.chatSettings.model
            let effective = models.contains(saved) ? saved : (models.first ?? saved)
            let next = ConnectionState.connected(model: effective)
            let connectionChanged = connectionState != next
            setConnectionStateIfChanged(next)

            // Context metadata + Compact % only when the serving model changes (fill also refreshes after turns; no need every poll).
            //
            // Gate on "have we asked about THIS model", not on `modelContextLimitTokens == nil`. Only an LM Studio endpoint publishes a context length, so against Ollama / llama.cpp / vLLM that field stays nil forever, the guard never closes, and the poll fires an extra metadata request plus a fill estimate every single second for the life of the process. One attempt per serving model is enough; a swap in the server re-probes because `effective` changes.
            guard connectionChanged || contextMetadataProbedModel != effective else { return }
            contextMetadataProbedModel = effective
            if let meta = try? await client.modelMetadata(for: effective) {
                if let n = meta.contextLength, n > 0, modelContextLimitTokens != n {
                    modelContextLimitTokens = n
                }
                if modelArchitectureMaxTokens != meta.architectureMaxContextLength {
                    modelArchitectureMaxTokens = meta.architectureMaxContextLength
                }
                let vision = meta.capabilities.contains(.vision)
                if modelSupportsVision != vision {
                    modelSupportsVision = vision
                }
                #if DEBUG
                if connectionChanged {
                    print(
                        "[Compact] context meta loaded=\(meta.contextLength.map(String.init) ?? "?") "
                        + "archMax=\(meta.architectureMaxContextLength.map(String.init) ?? "?") "
                        + "override=\(contextLimitOverrideTokens.map(String.init) ?? "nil") model=\(effective)"
                        + " vision=\(vision)"
                    )
                }
                #endif
            }
            refreshContextFillEstimate()
        } catch {
            setConnectionStateIfChanged(
                .disconnected(reason: LocalLLMClient.friendlyConnectionError(error))
            )
        }
    }

    /// Claude conversations: no network call on the 1 s poll (that would bill a request every second). A saved key counts as connected; a bad key surfaces on the first turn as the API's own error. Every picker model takes images and has a 1M-token window. Clearing `contextMetadataProbedModel` makes the local probe run again if the user switches back.
    private func applyClaudeConnectionState(_ provider: PersonaProviderConfig) {
        contextMetadataProbedModel = nil
        guard !PersonaProviderStore.anthropicAPIKey().isEmpty else {
            setConnectionStateIfChanged(.disconnected(reason: "no Claude API key"))
            return
        }
        setConnectionStateIfChanged(.connected(model: provider.conversationModel))
        if modelContextLimitTokens != Self.claudeContextTokens { modelContextLimitTokens = Self.claudeContextTokens }
        if !modelSupportsVision { modelSupportsVision = true }
    }

    /// Effective Vision support for Ensemble image attach (probe + App Settings force).
    var supportsVision: Bool {
        if modelSupportsVision { return true }
        let selection = ChatModelSelection(
            endpoint: appState.currentEndpointBaseURL,
            model: resolvedModel
        )
        return appState.chatSettings.forcedCapabilities(for: selection).contains(.vision)
    }

    /// Avoid redundant `@Observable` publishes on a 1s poll. Always sanitize disconnect reasons so the Ensemble toolbar pill never stores a raw NSError dump (even if a caller forgets friendlyConnectionError).
    private func setConnectionStateIfChanged(_ next: ConnectionState) {
        let cleaned: ConnectionState
        if case let .disconnected(reason) = next {
            cleaned = .disconnected(reason: LocalLLMClient.sanitizedConnectionReason(reason))
        } else {
            cleaned = next
        }
        guard connectionState != cleaned else { return }
        connectionState = cleaned
    }
}

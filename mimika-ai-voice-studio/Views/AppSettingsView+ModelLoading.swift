//
//  AppSettingsView+ModelLoading.swift
//  mimika-ai-voice-studio
//
//  The work behind the Local LLM section. Lists, loads, verifies and ejects models, and tests the connection.

import SwiftUI

extension AppSettingsView {

    // MARK: - Model actions

    /// Unload the selected model and free its memory on the server, leaving the pick in place so the status row falls back to "Not loaded — X" with its Load button. The generation bump matters: a `loadSelectedModel` verify poll may still be running, and without it that poll would re-publish `.loaded` seconds after the eject and the row would lie.
    func ejectSelectedModel() async {
        let model = workingCopy.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, let url = URL(string: workingBaseURL) else { return }

        modelLoadGeneration += 1
        let client = LocalLLMClient(baseURL: url)
        do {
            try await client.unloadModel(named: model)
            loadedModels = (try? await client.listServingModels()) ?? []
            modelLoadStatus = .idle
            modelLoadError = nil
            probeState = .idle
        } catch {
            modelLoadStatus = .failed(model, reason: "could not unload")
        }
    }

    func loadModels() async {
        modelLoadError = nil
        guard let url = URL(string: workingBaseURL) else {
            modelLoadError = "Invalid URL"
            return
        }
        let client = LocalLLMClient(baseURL: url)
        do {
            // Picker = full downloaded catalog; loaded list is separate (truth).
            async let catalogTask = client.listCatalogModels()
            async let servingTask = client.listServingModels()
            let catalog = try await catalogTask
            let serving = try await servingTask
            availableModels = Self.preferChatModelsFirst(catalog)
            loadedModels = serving

            if catalog.isEmpty {
                modelLoadError = "Server reachable — no models in catalog"
                return
            }
            if serving.isEmpty {
                modelLoadError = "Server reachable — no model loaded (pick one from the list)"
            } else {
                modelLoadError = nil
            }
            // Prefer keeping the saved pick if it's still in the catalog. Only auto-jump when empty/missing — never jump to an embedding model when a chat LLM is available. Suppress auto-load for programmatic sets.
            suppressModelAutoLoad = true
            defer { suppressModelAutoLoad = false }
            if workingCopy.model.isEmpty
                || !catalog.contains(where: { idsRoughlyMatch($0, workingCopy.model) }) {
                if let firstLoaded = serving.first(where: { !LocalLLMClient.isLikelyEmbeddingModel($0) })
                    ?? serving.first {
                    workingCopy.model = firstLoaded
                    modelLoadStatus = .loaded(firstLoaded)
                } else if let firstChat = catalog.first(where: { !LocalLLMClient.isLikelyEmbeddingModel($0) })
                    ?? catalog.first {
                    workingCopy.model = firstChat
                    // Not loaded — user can pick another; don't auto-load on refresh.
                    modelLoadStatus = .idle
                }
            } else if isSelectedModelLoaded {
                modelLoadStatus = .loaded(workingCopy.model)
            }
        } catch {
            modelLoadError = LocalLLMClient.friendlyConnectionError(error)
        }
    }

    /// Unload others + load `model` in LM Studio, then **poll** until the serving list confirms it (or we time out). Status UI stays honest the whole way.
    func loadSelectedModel(userPicked model: String) async {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let url = URL(string: workingBaseURL) else {
            modelLoadError = "Invalid URL"
            modelLoadStatus = .failed(trimmed, reason: "invalid URL")
            return
        }

        modelLoadGeneration += 1
        let generation = modelLoadGeneration
        modelLoadError = nil
        modelLoadStatus = .loading(trimmed)
        probeState = .probing

        let client = LocalLLMClient(baseURL: url)

        // Already live — verify once and finish.
        if let serving = try? await client.listServingModels(),
           serving.contains(where: { idsRoughlyMatch($0, trimmed) }) {
            guard generation == modelLoadGeneration else { return }
            loadedModels = serving
            modelLoadStatus = .loaded(trimmed)
            probeState = .ok(trimmed)
            return
        }

        do {
            _ = try await client.switchToModel(trimmed)
            guard generation == modelLoadGeneration else { return }
            modelLoadStatus = .verifying(trimmed)

            // Poll load state — load API can return before the instance is listed.
            let deadline = Date().addingTimeInterval(120)
            var lastServing: [String] = []
            while Date() < deadline {
                guard generation == modelLoadGeneration else { return }
                let serving = try await client.listServingModels()
                lastServing = serving
                loadedModels = serving
                if serving.contains(where: { idsRoughlyMatch($0, trimmed) }) {
                    modelLoadStatus = .loaded(trimmed)
                    probeState = .ok(trimmed)
                    modelLoadError = nil
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }

            guard generation == modelLoadGeneration else { return }
            let reason = lastServing.isEmpty
                ? "timed out waiting for load"
                : "load finished but model not listed as loaded"
            modelLoadStatus = .failed(trimmed, reason: reason)
            probeState = .fail(reason)
            modelLoadError = reason
        } catch {
            guard generation == modelLoadGeneration else { return }
            let reason = LocalLLMClient.friendlyConnectionError(error)
            modelLoadStatus = .failed(trimmed, reason: reason)
            modelLoadError = "Couldn't load model — \(reason)"
            probeState = .fail(reason)
        }
    }

    /// Prove the server is reachable **and** has a model loaded for chat. Does not treat the downloaded catalog as “connected.”
    func testConnection() async {
        probeState = .probing
        guard let url = URL(string: workingBaseURL) else {
            probeState = .fail("invalid URL")
            return
        }
        let client = LocalLLMClient(baseURL: url)
        do {
            async let catalogTask = client.listCatalogModels()
            async let servingTask = client.listServingModels()
            let catalog = try await catalogTask
            let serving = try await servingTask
            availableModels = Self.preferChatModelsFirst(catalog)
            loadedModels = serving

            let chatLoaded = serving.filter { !LocalLLMClient.isLikelyEmbeddingModel($0) }
            let selected = workingCopy.model.trimmingCharacters(in: .whitespacesAndNewlines)

            // Selected model must be loaded — not “some other model is loadable.”
            if !selected.isEmpty {
                if serving.contains(where: { idsRoughlyMatch($0, selected) }) {
                    if LocalLLMClient.isLikelyEmbeddingModel(selected) {
                        probeState = .fail("embedding model loaded — pick a chat LLM")
                        modelLoadError = "Selected model is for embeddings, not chat"
                    } else {
                        probeState = .ok(selected)
                        modelLoadError = nil
                    }
                    return
                }
                if serving.isEmpty {
                    probeState = .fail("no model loaded")
                    modelLoadError = "Server reachable — no model loaded (pick one from the list)"
                } else {
                    let live = chatLoaded.first ?? serving.first ?? "?"
                    probeState = .fail("selected model not loaded")
                    modelLoadError = "Loaded: \(live) — pick that model, or wait for your selection to finish loading"
                }
                return
            }

            if let live = chatLoaded.first {
                suppressModelAutoLoad = true
                workingCopy.model = live
                suppressModelAutoLoad = false
                modelLoadStatus = .loaded(live)
                probeState = .ok(live)
                modelLoadError = nil
            } else if !serving.isEmpty {
                probeState = .fail("no chat model loaded")
                modelLoadError = "Only embedding model(s) loaded — pick a chat LLM"
            } else if catalog.isEmpty {
                probeState = .fail("no models")
            } else {
                probeState = .fail("no model loaded")
                modelLoadError = "Server reachable — no model loaded (pick one from the list)"
            }
        } catch {
            probeState = .fail(LocalLLMClient.friendlyConnectionError(error))
        }
    }

    /// Chat LLMs first in the picker; embeddings last.
    private static func preferChatModelsFirst(_ ids: [String]) -> [String] {
        let chat = ids.filter { !LocalLLMClient.isLikelyEmbeddingModel($0) }
        let embed = ids.filter { LocalLLMClient.isLikelyEmbeddingModel($0) }
        return chat + embed
    }
}

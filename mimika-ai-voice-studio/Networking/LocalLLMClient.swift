//
//  LocalLLMClient.swift
//  mimika-ai-voice-studio
//
//  Talks to any OpenAI-compatible HTTP API. Originally LM Studio-only; the wire format is identical for Ollama (via its `/v1` facade), llama.cpp's `server`, vLLM, LocalAI, TabbyAPI, and OpenAI proper — so we renamed for honesty and to make it obvious from the UI that any of those providers work.
//
//  Two endpoints:
//    GET  /v1/models           — list available models (used for the picker + connection health check)
//    POST /v1/chat/completions — chat with `stream: true`; the response is SSE, each `data: {…}` line a JSON delta whose `choices[0].delta.content` is the next token chunk.

import Foundation

// MARK: - Uncached session

extension URLSession {
    /// The session every LLM client uses by default (local endpoint, persona writer, Anthropic). `.shared` writes every response into the on-disk URL cache, and the 1 s health poll's model lists alone dirtied 2.1 GB in 10 hours on 1.5.12 — enough for macOS to file a disk-writes resource report (MAVS-34). These responses are live server state, so caching them was never useful. Ephemeral keeps no disk cache and no persistent cookies; per-request `timeoutInterval` values still apply.
    nonisolated static let llm: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
}

// MARK: - LocalLLMClient

actor LocalLLMClient {
    enum ClientError: Error, CustomStringConvertible {
        case invalidURL(String)
        case httpError(status: Int, body: String?)
        case decodeFailed(String)
        case modelMetadataUnavailable(String)
        case visionUnavailable(String)
        case imagePayloadTooLarge
        case cancelled

        var description: String {
            switch self {
            case let .invalidURL(s): return "invalid LLM endpoint URL: \(s)"
            case let .httpError(s, body): return "LLM endpoint HTTP \(s)\(body.map { ": \($0)" } ?? "")"
            case let .decodeFailed(s): return "failed to decode response: \(s)"
            case let .modelMetadataUnavailable(model): return "capability metadata unavailable for \(model)"
            case let .visionUnavailable(model): return "\(model) no longer supports Vision"
            case .imagePayloadTooLarge: return "image history exceeds the 64 MiB request limit"
            case .cancelled: return "request cancelled"
            }
        }
    }

    /// Structured-output mode for `completeChat`. `.jsonObject` asks the server for OpenAI's `{"type":"json_object"}` response_format; servers that don't support it simply ignore the field, which is why callers (the persona-writer) ALSO run the output through a tolerant JSON extractor and retry once with `.text` on failure.
    enum ResponseFormat: Sendable {
        case text
        case jsonObject
    }

    let baseURL: URL
    let session: URLSession

    init(baseURL: URL, session: URLSession = .llm) {
        self.baseURL = baseURL
        self.session = session
    }

    // MARK: - Models

    /// GET /v1/models — catalog of model IDs known to the endpoint. On LM Studio this includes *downloaded* models, not only loaded ones. Prefer `listServingModels()` for connection health.
    func listModels() async throws -> [String] {
        let url = baseURL.appendingPathComponent("v1/models")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpError(status: http.statusCode, body: String(data: data, encoding: .utf8))
        }
        do {
            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return decoded.data.map { $0.id }
        } catch {
            throw ClientError.decodeFailed("\(error)")
        }
    }

    /// Models that can actually serve chat right now.
    ///
    /// LM Studio: **only** non-empty `loaded_instances` from `/api/v1/models`. An empty list means the server is up but nothing is loaded — we deliberately do **not** fall back to OpenAI `/v1/models` (that endpoint lists every downloaded model and caused false “✓ connected” results).
    ///
    /// Other OpenAI-compatible servers (no native LM Studio API): `/v1/models`.
    func listServingModels() async throws -> [String] {
        do {
            let response = try await fetchLMStudioModels()
            // Native API answered — trust load state even when empty.
            return response.servingModelIDs()
        } catch let error as ClientError {
            switch error {
            case .httpError(let status, _) where status == 404 || status == 405:
                // Not LM Studio (or old build without /api/v1/models).
                return try await listModels()
            case .decodeFailed:
                return try await listModels()
            default:
                // Network / 5xx / auth: surface the failure — never invent “serving” models from the catalog.
                throw error
            }
        }
    }

    /// Downloaded / known models for the picker (may include unloaded ones). LM Studio: catalog keys from `/api/v1/models`. Else OpenAI `/v1/models`.
    func listCatalogModels() async throws -> [String] {
        do {
            let response = try await fetchLMStudioModels()
            let catalog = response.catalogModelIDs()
            return catalog.isEmpty ? try await listModels() : catalog
        } catch let error as ClientError {
            switch error {
            case .httpError(let status, _) where status == 404 || status == 405:
                return try await listModels()
            case .decodeFailed:
                return try await listModels()
            default:
                throw error
            }
        }
    }

    /// True for embedding-only catalog entries (not chat LLMs).
    nonisolated static func isLikelyEmbeddingModel(_ id: String) -> Bool {
        let l = id.lowercased()
        return l.contains("embed")
            || l.contains("embedding")
            || l.contains("nomic-embed")
            || l.contains("text-embedding")
    }

    /// POST `/api/v1/models/load` — load a catalog model into memory (LM Studio). Long timeout: large models can take minutes.
    @discardableResult
    func loadModel(_ model: String, contextLength: Int? = nil) async throws -> String {
        let url = baseURL.appendingPathComponent("api/v1/models/load")
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model]
        if let contextLength, contextLength > 0 {
            body["context_length"] = contextLength
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpError(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8)
            )
        }
        // Prefer instance_id from JSON; fall back to requested model key.
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let id = obj["instance_id"] as? String, !id.isEmpty { return id }
            if let id = obj["model_instance_id"] as? String, !id.isEmpty { return id }
        }
        return model
    }

    /// POST `/api/v1/models/unload` — free a loaded instance (LM Studio).
    func unloadModel(instanceID: String) async throws {
        let url = baseURL.appendingPathComponent("api/v1/models/unload")
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["instance_id": instanceID]
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpError(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8)
            )
        }
    }

    /// Free every loaded instance of `model`, resolving the instance ids itself so a caller holding only a model id can eject it. Throws `modelMetadataUnavailable` on a server that does not publish LM Studio's model list, because unload is an LM Studio API with no OpenAI-compatible equivalent — a silent no-op there would read as a successful eject.
    func unloadModel(named model: String) async throws {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ClientError.invalidURL("empty model id")
        }
        guard let snapshot = try? await fetchLMStudioModels() else {
            throw ClientError.modelMetadataUnavailable(trimmed)
        }
        for instanceID in snapshot.loadedInstanceIDs(for: trimmed) {
            try await unloadModel(instanceID: instanceID)
        }
    }

    /// Ensure `model` is loaded for chat. On LM Studio: unload other instances, then load the target. On other servers: no-op if the id is in the catalog. Returns the effective serving id when known.
    @discardableResult
    func switchToModel(_ model: String, contextLength: Int? = nil) async throws -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ClientError.invalidURL("empty model id")
        }
        // LM Studio path: full catalog + load state.
        if let snapshot = try? await fetchLMStudioModels() {
            if snapshot.isServing(trimmed) {
                return trimmed
            }
            // Free other loads so we don't stack multi-GB models.
            for instanceID in snapshot.loadedInstanceIDs() {
                try? await unloadModel(instanceID: instanceID)
            }
            return try await loadModel(trimmed, contextLength: contextLength)
        }
        // Non-LM Studio: OpenAI-compat hosts usually load by name on first chat.
        let catalog = try await listModels()
        guard catalog.contains(where: {
            $0 == trimmed || $0.hasSuffix(trimmed) || trimmed.hasSuffix($0)
        }) else {
            throw ClientError.modelMetadataUnavailable(trimmed)
        }
        return trimmed
    }

    /// GET /api/v1/models — full LM Studio catalog + load state.
    func fetchLMStudioModels() async throws -> LMStudioModelsResponse {
        let url = baseURL.appendingPathComponent("api/v1/models")
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "GET"
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpError(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8)
            )
        }
        do {
            return try JSONDecoder().decode(LMStudioModelsResponse.self, from: data)
        } catch {
            throw ClientError.decodeFailed("\(error)")
        }
    }

    /// GET /api/v1/models — authoritative LM Studio capabilities for one model.
    func modelCapabilities(for model: String) async throws -> ModelCapabilities {
        try await modelMetadata(for: model).capabilities
    }

    /// GET /api/v1/models — capabilities plus public reasoning controls.
    func modelMetadata(for model: String) async throws -> ModelCapabilityMetadata {
        let decoded = try await fetchLMStudioModels()
        guard
            let entry = decoded.models.first(where: {
                $0.key == model || $0.loadedInstances.contains { $0.id == model }
            }),
            let metadata = entry.capabilities
        else {
            throw ClientError.modelMetadataUnavailable(model)
        }
        var result: ModelCapabilities = []
        if metadata.vision { result.insert(.vision) }
        if metadata.trainedForToolUse { result.insert(.tools) }
        if metadata.reasoning?.indicatesSupport == true {
            result.insert(.reasoning)
        }
        // Loaded instance n_ctx is the true server ceiling for this session. Architecture max is the model’s published ceiling (often much higher).
        let architectureMax = entry.maxContextLength.flatMap { $0 > 0 ? $0 : nil }
        let loaded = entry.loadedContextLength(for: model)
        let contextLimit = loaded ?? entry.resolvedContextLength
        return ModelCapabilityMetadata(
            capabilities: result,
            reasoning: metadata.reasoning?.configuration,
            contextLength: contextLimit,
            architectureMaxContextLength: architectureMax
        )
    }
}

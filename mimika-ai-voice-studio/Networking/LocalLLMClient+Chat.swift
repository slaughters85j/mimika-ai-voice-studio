//
//  LocalLLMClient+Chat.swift
//  mimika-ai-voice-studio
//
//  Chat completions, streaming and one shot.

import Foundation

extension LocalLLMClient {

    // MARK: - Chat constants

    /// Timeout for `/v1/chat/completions` (both streaming and one-shot).
    ///
    /// Not the URLRequest default of 60 s: requesting a model LM Studio has not loaded makes the completion call itself trigger the load, so it waits out the same multi-minute cold start `loadModel` is given 600 s for. At 60 s the first request against a large model times out and only succeeds on retry — a real stall on the first New Cast after starting LM Studio.
    ///
    /// This is an *inactivity* timeout, not a total one: once tokens start streaming each packet resets it, so a long generation is unaffected. It only bounds how long we wait for the server to say anything at all.
    private static let completionTimeout: TimeInterval = 300

    /// `reasoning_effort` for the app's own calls — director, rolling summary, sidebar theme. Sent unconditionally: they want a name, a sentence and a blurb, and thinking eats their tight budgets (the director gets 16 tokens) and returns empty, silently, because each has a fallback.
    nonisolated static let utilityReasoningEffort = "none"

    /// Retry once with `max_tokens` REMOVED when a turn produced only reasoning.
    ///
    /// `max_tokens` caps reasoning tokens too, so a 250-token reply budget stops a thinking model mid-thought and the speaker renders blank. Measured on qwen3.5-35b-a3b: 2,947 reasoning deltas before the first content delta, then a 32-delta answer — but uncapped it stopped itself at ~2,980, so no fixed headroom number is right. The cap stays on the first attempt to keep ordinary replies short.
    ///
    /// `enable_thinking: false` and `/no_think` were both tested against this model and both ignored. Neither is a route to fixing this.
    nonisolated static let retriesUncappedOnStarvedReasoning = true

    // MARK: - Chat streaming

    /// POST /v1/chat/completions with `stream: true`. Returns an async stream of token-delta strings (the `choices[0].delta.content` values). On `[DONE]` or stream end, the AsyncThrowingStream finishes normally. On HTTP / decode / network error, the stream throws.
    nonisolated func streamChat(
        messages: [ChatMessage],
        model: String,
        systemPrompt: String = "",
        temperature: Double? = nil,
        stop: [String]? = nil,
        maxTokens: Int? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        repeatPenalty: Double? = nil,
        reasoningEffort: String? = nil,
        includeReasoning: Bool = false,
        retryUncapped: Bool = LocalLLMClient.retriesUncappedOnStarvedReasoning
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    let events = self.streamChatEvents(
                        messages: messages,
                        model: model,
                        systemPrompt: systemPrompt,
                        temperature: temperature,
                        stop: stop,
                        maxTokens: maxTokens,
                        topP: topP,
                        topK: topK,
                        repeatPenalty: repeatPenalty,
                        reasoningEffort: reasoningEffort,
                        includeReasoning: includeReasoning,
                        retryUncapped: retryUncapped
                    )
                    for try await event in events {
                        if case let .delta(text) = event {
                            continuation.yield(text)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: ClientError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streaming chat events for Solo Chat, including validated HTTP acceptance.
    nonisolated func streamChatEvents(
        messages: [ChatMessage],
        model: String,
        systemPrompt: String = "",
        temperature: Double? = nil,
        stop: [String]? = nil,
        maxTokens: Int? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        repeatPenalty: Double? = nil,
        reasoningEffort: String? = nil,
        includeReasoning: Bool = false,
        retryUncapped: Bool = LocalLLMClient.retriesUncappedOnStarvedReasoning
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream<ChatStreamEvent, Error> { continuation in
            let task = Task {
                do {
                    try await self.runStreamChat(
                        messages: messages,
                        model: model,
                        systemPrompt: systemPrompt,
                        temperature: temperature,
                        stop: stop,
                        maxTokens: maxTokens,
                        topP: topP,
                        topK: topK,
                        repeatPenalty: repeatPenalty,
                        reasoningEffort: reasoningEffort,
                        includeReasoning: includeReasoning,
                        retryUncapped: retryUncapped,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: ClientError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStreamChat(
        messages: [ChatMessage],
        model: String,
        systemPrompt: String,
        temperature: Double?,
        stop: [String]?,
        maxTokens: Int?,
        topP: Double?,
        topK: Int?,
        repeatPenalty: Double?,
        reasoningEffort: String?,
        includeReasoning: Bool,
        retryUncapped: Bool,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        // One retry, only when the first attempt yielded nothing — so it cannot duplicate transcript text or audio.
        let canRetry = retryUncapped && maxTokens != nil
        let outcome = try await streamAttempt(
            messages: messages, model: model, systemPrompt: systemPrompt, temperature: temperature,
            stop: stop, maxTokens: maxTokens, topP: topP, topK: topK, repeatPenalty: repeatPenalty,
            reasoningEffort: reasoningEffort, includeReasoning: includeReasoning,
            announceAcceptance: true, isFinalAttempt: !canRetry, continuation: continuation
        )
        guard case .starvedByReasoning = outcome else { return }
        // `maxTokens: nil` — the cap is what starved it, so the retry sends no cap at all.
        _ = try await streamAttempt(
            messages: messages, model: model, systemPrompt: systemPrompt, temperature: temperature,
            stop: stop, maxTokens: nil, topP: topP, topK: topK,
            repeatPenalty: repeatPenalty, reasoningEffort: reasoningEffort,
            includeReasoning: includeReasoning, announceAcceptance: false, isFinalAttempt: true,
            continuation: continuation
        )
    }

    /// Result of one streaming attempt.
    private enum StreamAttemptOutcome {
        case completed
        /// The server stopped at `max_tokens` having produced reasoning but no content — the thinking consumed the whole budget. Nothing was yielded, so the caller may repeat with a bigger one.
        case starvedByReasoning
    }

    /// One POST plus SSE read. Content deltas are yielded with inline `<think>` spans removed.
    private func streamAttempt(
        messages: [ChatMessage],
        model: String,
        systemPrompt: String,
        temperature: Double?,
        stop: [String]?,
        maxTokens: Int?,
        topP: Double?,
        topK: Int?,
        repeatPenalty: Double?,
        reasoningEffort: String?,
        includeReasoning: Bool,
        announceAcceptance: Bool,
        isFinalAttempt: Bool,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws -> StreamAttemptOutcome {
        let url = baseURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url, timeoutInterval: Self.completionTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let encodedImageBytes = messages
            .flatMap(\.attachments)
            .reduce(0) { $0 + $1.encodedURLByteCount }
        guard encodedImageBytes <= ChatImageLimits.maxEncodedRequestBytes else {
            throw ClientError.imagePayloadTooLarge
        }

        var apiMessages: [APIMessage] = []
        if !systemPrompt.isEmpty {
            apiMessages.append(APIMessage(role: "system", content: .text(systemPrompt)))
        }
        apiMessages.append(contentsOf: messages.map(APIMessage.init))

        let body = ChatRequest(
            model: model,
            messages: apiMessages,
            stream: true,
            temperature: temperature,
            stop: stop,
            max_tokens: maxTokens,
            top_p: topP,
            top_k: topK,
            repeat_penalty: repeatPenalty,
            reasoning_effort: reasoningEffort
        )
        req.httpBody = try JSONEncoder().encode(body)

        #if DEBUG
        // Every sampling field actually put on the wire. `nil` means the field is OMITTED from the JSON, so the server falls back to its own per-model default — which is how a UI toggle can read "off" while the model still thinks.
        let effort: String = reasoningEffort ?? "OMITTED"
        let cap: String = maxTokens == nil ? "OMITTED" : "\(maxTokens!)"
        let temp: String = temperature == nil ? "OMITTED" : "\(temperature!)"
        let p: String = topP == nil ? "OMITTED" : "\(topP!)"
        let k: String = topK == nil ? "OMITTED" : "\(topK!)"
        let penalty: String = repeatPenalty == nil ? "OMITTED" : "\(repeatPenalty!)"
        let stopCount: Int = stop?.count ?? 0
        print("[Inference] model=\(model) reasoning_effort=\(effort) max_tokens=\(cap) temperature=\(temp) top_p=\(p) top_k=\(k) repeat_penalty=\(penalty) stopSequences=\(stopCount)")
        #endif

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            // Drain the body for the error message.
            var collected = Data()
            for try await b in bytes { collected.append(b) }
            throw ClientError.httpError(status: http.statusCode, body: String(data: collected, encoding: .utf8))
        }
        if announceAcceptance {
            continuation.yield(.accepted(statusCode: http.statusCode))
        }

        // Reasoning models (gpt-oss via LM Studio, DeepSeek-R1, …) stream their chain-of-thought in a SEPARATE channel and may leave `content` empty entirely. We never merge that into the live content stream (callers would speak it). When `includeReasoning` is set we buffer it and, only if NO content ever arrives, surface it once at the end as a fallback — the LM Studio "content empty, reasoning populated" case the persona-writer needs so its JSONExtractor can still recover the object.
        var reasoningFallback = ""
        var yieldedContent = false
        // Some models inline thoughts in `content` as `<think>` spans; unstripped, a cast member reads them aloud.
        var thinkFilter = ThinkTagFilter()
        var sawReasoning = false
        var finishReason: String?

        for try await line in bytes.lines {
            try Task.checkCancellation()

            // SSE format: each event is "data: <payload>\n\n". We get one line at a time via `.lines`; blank lines are separators we can skip.
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst("data: ".count))
            if payload == "[DONE]" { break }
            guard let payloadData = payload.data(using: .utf8) else { continue }

            do {
                let delta = try JSONDecoder().decode(ChatStreamChunk.self, from: payloadData)
                let choice = delta.choices.first
                let chunk = choice?.delta
                if let reason = choice?.finish_reason, !reason.isEmpty {
                    finishReason = reason
                }
                if let content = chunk?.content, !content.isEmpty {
                    // Count filtered output, not raw: an all-`<think>` chunk must not pass as a real answer.
                    let visible = thinkFilter.filter(content)
                    if !visible.isEmpty {
                        yieldedContent = true
                        continuation.yield(.delta(visible))
                    }
                } else if let r = chunk?.reasoning ?? chunk?.reasoning_content, !r.isEmpty {
                    sawReasoning = true
                    if includeReasoning { reasoningFallback += r }
                }
            } catch {
                // Some servers (e.g. LM Studio) occasionally send partial JSON or non-content events (e.g. role-only deltas). Silently ignore — those aren't tokens we care about.
                continue
            }
        }
        // A held partial tag that never completed was ordinary text — release it.
        let tail = thinkFilter.flush()
        if !tail.isEmpty {
            yieldedContent = true
            continuation.yield(.delta(tail))
        }

        // Hit the cap while still thinking, so no content was ever written. Report it rather than render a blank turn.
        if !isFinalAttempt, !yieldedContent, sawReasoning, finishReason == "length" {
            return .starvedByReasoning
        }

        // Only when the model produced NO content do we surface the buffered reasoning — so a model that answered normally never leaks its thoughts.
        if includeReasoning, !yieldedContent, !reasoningFallback.isEmpty {
            continuation.yield(.delta(reasoningFallback))
        }
        return .completed
    }

    // MARK: - Chat completion (non-streaming)

    /// POST /v1/chat/completions with `stream: false`. Returns the whole `choices[0].message.content` in one shot. Used by the persona-writer: JSON output is atomic (there's nothing to do with a partial JSON token feed) and the streaming path silently swallows per-line decode errors, which would mask malformed JSON. `responseFormat: .jsonObject` sends OpenAI's structured-output hint when the server supports it; callers still defend with a tolerant extractor + a `.text` retry.
    func completeChat(
        messages: [ChatMessage],
        model: String,
        systemPrompt: String = "",
        temperature: Double? = nil,
        responseFormat: ResponseFormat = .text,
        reasoningEffort: String? = nil
    ) async throws -> String {
        let url = baseURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url, timeoutInterval: Self.completionTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var apiMessages: [APIMessage] = []
        if !systemPrompt.isEmpty {
            apiMessages.append(APIMessage(role: "system", content: .text(systemPrompt)))
        }
        apiMessages.append(contentsOf: messages.map(APIMessage.init))

        let rf: ResponseFormatDTO? = (responseFormat == .jsonObject)
            ? ResponseFormatDTO(type: "json_object")
            : nil
        let body = ChatRequest(
            model: model,
            messages: apiMessages,
            stream: false,
            temperature: temperature,
            response_format: rf,
            reasoning_effort: reasoningEffort
        )
        req.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.httpError(status: -1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpError(status: http.statusCode, body: String(data: data, encoding: .utf8))
        }
        do {
            let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
            return decoded.choices.first?.message.content ?? ""
        } catch {
            throw ClientError.decodeFailed("\(error)")
        }
    }
}

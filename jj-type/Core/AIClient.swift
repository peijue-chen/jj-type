//
//  AIClient.swift
//  jj-type
//
//  OpenAI-compatible chat-completions client.
//
//  Three entry points sharing one response decoder:
//   · complete()        — non-streaming, 30 s (short probes and plain calls)
//   · stream()          — SSE streaming, 60 s request / 300 s resource, used by
//                         the translate window and the result panel so a long
//                         paragraph no longer dies on the 30 s timeout
//   · completeVision()  — one image + one instruction (screenshot AI)
//
//  The original 30 s `complete` behaviour is deliberately unchanged: the
//  connection probe depends on it.
//

import Foundation

nonisolated enum AIError: LocalizedError {
    case invalidURL(String)
    case http(status: Int, message: String)
    case noValidResult(truncated: Bool)
    case malformedResponse
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let baseURL):
            return "无效的服务地址：\(baseURL)，请检查 Base URL 配置"
        case .http(let status, let message):
            return "请求失败（HTTP \(status)）：\(message)"
        case .noValidResult(let truncated):
            return truncated
                ? "AI 返回异常（推理内容被截断，重试仍无有效结果），请重试或更换模型"
                : "AI 返回异常（未包含有效结果，可能被截断），请重试"
        case .malformedResponse:
            return "AI 返回格式异常，请重试或更换模型"
        case .network(let message):
            return "网络错误：\(message)"
        }
    }
}

final class AIClient {
    /// One message content part. Text-only messages encode as a plain string
    /// (identical wire format to before); multimodal ones as the OpenAI
    /// content-part array.
    struct Message: Codable {
        let role: String
        let parts: [Part]
        // Reasoning-style models (GLM/DeepSeek via OpenAI-compatible servers)
        // can return an empty content with the payload in reasoning_content.
        let reasoningContent: String?

        enum Part {
            case text(String)
            case imageURL(String)
        }

        init(role: String, content: String) {
            self.role = role
            self.parts = [.text(content)]
            self.reasoningContent = nil
        }

        init(role: String, text: String, imageDataURL: String) {
            self.role = role
            self.parts = [.text(text), .imageURL(imageDataURL)]
            self.reasoningContent = nil
        }

        private enum CodingKeys: String, CodingKey {
            case role, content, reasoningContent = "reasoning_content"
        }

        private struct ContentPart: Codable {
            let type: String
            let text: String?
            let imageURL: ImageURL?

            private enum CodingKeys: String, CodingKey {
                case type, text
                // Serialised as `{"type":"image_url","image_url":{"url":…}}`.
                // The synthesized name was `imageURL` — a 422 on every vision
                // request ("missing field 'image_url'").
                case imageURL = "image_url"
            }

            struct ImageURL: Codable {
                let url: String
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            role = try container.decodeIfPresent(String.self, forKey: .role) ?? "assistant"
            reasoningContent = try container.decodeIfPresent(String.self,
                                                             forKey: .reasoningContent)
            if let string = try? container.decodeIfPresent(String.self, forKey: .content) {
                parts = [.text(string)]
            } else {
                let decoded = (try? container.decodeIfPresent([ContentPart].self,
                                                              forKey: .content)) ?? []
                parts = decoded.map { part in
                    if part.type == "image_url", let url = part.imageURL?.url {
                        return .imageURL(url)
                    }
                    return .text(part.text ?? "")
                }
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(role, forKey: .role)
            // Single text part → plain string (the shape every compatible
            // server understands); anything multimodal → content-part array.
            if parts.count == 1, case .text(let text) = parts[0] {
                try container.encode(text, forKey: .content)
            } else {
                let encoded = parts.map { part -> ContentPart in
                    switch part {
                    case .text(let value):
                        return ContentPart(type: "text", text: value, imageURL: nil)
                    case .imageURL(let url):
                        return ContentPart(type: "image_url", text: nil,
                                           imageURL: ContentPart.ImageURL(url: url))
                    }
                }
                try container.encode(encoded, forKey: .content)
            }
            try container.encodeIfPresent(reasoningContent, forKey: .reasoningContent)
        }

        /// Joined text of every text part (the answer lives here).
        var textContent: String {
            parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined()
        }
    }

    struct ResponseFormat: Codable {
        let type: String
        static let jsonObject = ResponseFormat(type: "json_object")
    }

    struct RequestBody: Codable {
        let model: String
        let messages: [Message]
        let temperature: Double
        let response_format: ResponseFormat?
        let max_tokens: Int?
        let stream: Bool?

        init(model: String, messages: [Message], temperature: Double,
             responseFormat: ResponseFormat?, maxTokens: Int?, stream: Bool?) {
            self.model = model
            self.messages = messages
            self.temperature = temperature
            self.response_format = responseFormat
            self.max_tokens = maxTokens
            self.stream = stream
        }
    }

    struct APIErrorBody: Codable {
        let message: String?
    }

    struct Choice: Codable {
        let message: Message
        let finish_reason: String?
    }

    struct ResponseBody: Codable {
        let choices: [Choice]?
        let error: APIErrorBody?
    }

    /// One SSE chunk of a streaming completion.
    private struct StreamChunk: Codable {
        struct Delta: Codable {
            let content: String?
            let reasoning_content: String?
        }
        struct StreamChoice: Codable {
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [StreamChoice]?
        let error: APIErrorBody?
    }

    /// Usable output of one completion attempt (empty text = nothing recoverable).
    private struct Completion {
        var text: String = ""
        var finishReason: String?
    }

    /// Single shared short-request session (AGENTS.md convention).
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Long-running session for streamed and vision requests. A 300 s resource
    /// budget is the whole point: a long paragraph used to hit the 30 s wall.
    private static let longSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    // MARK: - Non-streaming

    /// POST {baseURL}/chat/completions and return parse-ready output:
    /// content when present; otherwise the LAST valid JSON rehearsed inside
    /// reasoning_content (thinking text is NEVER returned raw). When nothing
    /// valid is recovered and the model was cut by max_tokens, one automatic
    /// retry runs at a doubled budget before a clean error is thrown.
    ///
    /// `jsonMode` (default true) forces `response_format: json_object` — the
    /// contract the {"corrected","translation"} parser needs. Plain-text callers
    /// (quick actions) MUST pass false: forcing JSON mode onto a "output only
    /// the text" instruction made long selections come back as truncated or
    /// multi-key JSON the plain-text extractor could not recover.
    func complete(provider: ProviderConfig, apiKey: String,
                  systemPrompt: String, userPrompt: String,
                  jsonMode: Bool = true) async throws -> String {
        let messages = [Message(role: "system", content: systemPrompt),
                        Message(role: "user", content: userPrompt)]
        var completion = try await attempt(provider: provider, apiKey: apiKey,
                                           messages: messages, maxTokens: 4096,
                                           jsonMode: jsonMode)
        if completion.text.isEmpty, completion.finishReason == "length" {
            // Truncated mid-reasoning — retry once with a doubled budget.
            completion = try await attempt(provider: provider, apiKey: apiKey,
                                           messages: messages, maxTokens: 8192,
                                           jsonMode: jsonMode)
            guard !completion.text.isEmpty else {
                throw AIError.noValidResult(truncated: true)
            }
        }
        guard !completion.text.isEmpty else {
            throw AIError.noValidResult(truncated: false)
        }
        return completion.text
    }

    /// Minimal connectivity probe ("Reply with exactly: OK"). Short 10 s timeout.
    /// Returns elapsed milliseconds; throws AIError on failure.
    @discardableResult
    func testConnection(provider: ProviderConfig, apiKey: String) async throws -> Int {
        let started = Date()
        // Plain text probe on purpose: JSON mode is unnecessary here, and strict
        // OpenAI-compatible servers reject `response_format: json_object` unless
        // the messages ask for JSON — that cost a guaranteed 400 + retry per test.
        let completion = try await send(provider: provider, apiKey: apiKey,
                                        messages: [Message(role: "user",
                                                           content: "Reply with exactly: OK")],
                                        responseFormat: nil, maxTokens: 256, timeout: 10)
        guard !completion.text.isEmpty else {
            throw AIError.noValidResult(truncated: completion.finishReason == "length")
        }
        return Int(Date().timeIntervalSince(started) * 1000)
    }

    // MARK: - Vision

    /// One image + one instruction. The image is sent as a data URL, so no
    /// upload endpoint or bucket is involved (explicit product decision).
    /// Response handling is the shared decoder — reasoning models included.
    func completeVision(provider: ProviderConfig, apiKey: String,
                        systemPrompt: String, userPrompt: String,
                        imageDataURL: String) async throws -> String {
        let messages = [Message(role: "system", content: systemPrompt),
                        Message(role: "user", text: userPrompt, imageDataURL: imageDataURL)]
        let completion = try await attempt(provider: provider, apiKey: apiKey,
                                           messages: messages, maxTokens: 4096,
                                           jsonMode: false, useLongSession: true)
        guard !completion.text.isEmpty else {
            throw AIError.noValidResult(truncated: completion.finishReason == "length")
        }
        return completion.text
    }

    // MARK: - Streaming

    /// Streams a completion, invoking `onDelta` with the RAW accumulated
    /// content so far (already reduced to plain text: thinking tags stripped,
    /// and in JSON mode only the growing "translation" / "corrected" value).
    ///
    /// Servers that ignore `stream: true` (or answer with plain JSON) are
    /// handled transparently: a non-SSE content type is read whole and
    /// decoded by the shared decoder, and `onDelta` fires once with the final
    /// text. Returns the SAME shape `complete()` returns, so callers keep
    /// using `PromptBuilder.parse`.
    func stream(provider: ProviderConfig, apiKey: String,
                systemPrompt: String, userPrompt: String,
                jsonMode: Bool = true,
                onDelta: @escaping @MainActor (String) -> Void) async throws -> String {
        try await stream(provider: provider, apiKey: apiKey,
                         systemPrompt: systemPrompt, userPrompt: userPrompt,
                         jsonMode: jsonMode, sendJSONFormat: jsonMode,
                         onDelta: onDelta)
    }

    /// Multi-turn streaming: the caller supplies the complete conversation
    /// (system prompt included), which the result panel's follow-up questions
    /// need to carry the source + result context and prior Q&A rounds.
    func stream(provider: ProviderConfig, apiKey: String,
                messages: [Message],
                jsonMode: Bool = false,
                onDelta: @escaping @MainActor (String) -> Void) async throws -> String {
        try await stream(provider: provider, apiKey: apiKey, messages: messages,
                         jsonMode: jsonMode, sendJSONFormat: jsonMode,
                         onDelta: onDelta)
    }

    /// `jsonMode` controls DECODING (what counts as an answer); `sendJSONFormat`
    /// controls whether response_format is sent at all. They are separate so a
    /// strict endpoint that rejects response_format (HTTP 400) can be retried
    /// without it — same compatibility fallback `complete()` has always had.
    private func stream(provider: ProviderConfig, apiKey: String,
                        systemPrompt: String, userPrompt: String,
                        jsonMode: Bool, sendJSONFormat: Bool,
                        onDelta: @escaping @MainActor (String) -> Void) async throws -> String {
        let messages = [Message(role: "system", content: systemPrompt),
                        Message(role: "user", content: userPrompt)]
        return try await stream(provider: provider, apiKey: apiKey, messages: messages,
                                jsonMode: jsonMode, sendJSONFormat: sendJSONFormat,
                                onDelta: onDelta)
    }

    private func stream(provider: ProviderConfig, apiKey: String,
                        messages: [Message],
                        jsonMode: Bool, sendJSONFormat: Bool,
                        onDelta: @escaping @MainActor (String) -> Void) async throws -> String {
        let request = try makeRequest(provider: provider, apiKey: apiKey,
                                      messages: messages,
                                      responseFormat: sendJSONFormat ? .jsonObject : nil,
                                      maxTokens: 4096, timeout: nil, stream: true)
        DiagnosticLog.note("sse → \(provider.model) json=\(jsonMode) fmt=\(sendJSONFormat)")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await Self.longSession.bytes(for: request)
        } catch let error as URLError {
            DiagnosticLog.note("sse ✗ network \(error.code.rawValue)")
            throw AIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw AIError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count > 4096 { break }
                }
            } catch { /* the status code is the real error */ }
            let message = Self.serverMessage(from: body)
            DiagnosticLog.note("sse ✗ status \(http.statusCode): \(message.prefix(120))")
            if http.statusCode == 400, sendJSONFormat {
                // Compatibility fallback: some strict endpoints reject
                // response_format. Retry once without it (the response is
                // discarded anyway, so a fresh request is safe).
                DiagnosticLog.note("sse ↺ 400 — retrying without response_format")
                return try await stream(provider: provider, apiKey: apiKey,
                                        messages: messages,
                                        jsonMode: jsonMode, sendJSONFormat: false,
                                        onDelta: onDelta)
            }
            throw AIError.http(status: http.statusCode, message: message)
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard contentType.contains("text/event-stream") else {
            // Server ignored `stream` — read it whole and reuse the decoder.
            var body = Data()
            do {
                for try await byte in bytes { body.append(byte) }
            } catch let error as URLError {
                throw AIError.network(error.localizedDescription)
            }
            let completion = try Self.decodeResponse(body, jsonMode: jsonMode)
            guard !completion.text.isEmpty else {
                throw AIError.noValidResult(truncated: completion.finishReason == "length")
            }
            DiagnosticLog.note("sse ↺ non-SSE response, \(completion.text.count) chars")
            await MainActor.run { onDelta(completion.text) }
            return completion.text
        }

        var parser = SSEParser()
        var raw = ""            // accumulated delta content
        var rawReasoning = ""   // accumulated delta.reasoning_content
        var lastPreview = ""
        var sawError: String?
        var finishReason: String?

        do {
            for try await line in bytes.lines {
                let payloads = parser.consume(line + "\n")
                for payload in payloads {
                    if payload == "[DONE]" { continue }
                    guard let data = payload.data(using: .utf8) else { continue }
                    let chunk: StreamChunk
                    do {
                        chunk = try JSONDecoder().decode(StreamChunk.self, from: data)
                    } catch {
                        continue
                    }
                    if let message = chunk.error?.message, !message.isEmpty {
                        sawError = message
                        continue
                    }
                    guard let choice = chunk.choices?.first else { continue }
                    if let reason = choice.finish_reason, !reason.isEmpty {
                        finishReason = reason
                    }
                    guard let delta = choice.delta else { continue }
                    if let content = delta.content { raw += content }
                    // Reasoning models may stream the answer only in thinking
                    // (content stays empty) — accumulate it for recovery.
                    if let reasoning = delta.reasoning_content { rawReasoning += reasoning }
                }
                // Preview follows content. JSON mode may fall back to thinking
                // (its answer values are extracted, so no prose leaks); plain
                // mode MUST NOT preview reasoning_content — reasoning models
                // expose raw thinking there and it would show up as the answer
                // until content starts.
                let previewSource = !jsonMode
                    ? raw
                    : (raw.isEmpty ? rawReasoning : raw)
                if !previewSource.isEmpty {
                    let preview = Self.previewText(previewSource, jsonMode: jsonMode)
                    if preview != lastPreview {
                        lastPreview = preview
                        await MainActor.run { onDelta(preview) }
                    }
                }
            }
        } catch let error as URLError {
            // A dropped connection mid-stream is only fatal when nothing usable
            // arrived; otherwise the partial answer is still worth showing.
            DiagnosticLog.note("sse ✗ mid-stream \(error.code.rawValue) after \(raw.count) chars")
            if raw.isEmpty, rawReasoning.isEmpty {
                throw AIError.network(error.localizedDescription)
            }
        }

        if let sawError, raw.isEmpty, rawReasoning.isEmpty {
            throw AIError.http(status: 200, message: sawError)
        }
        var final = Self.finalText(raw, jsonMode: jsonMode)
        if final.isEmpty, !rawReasoning.isEmpty {
            // Same recovery rules as the non-streaming decoder: JSON mode
            // rescues the last valid object, plain mode unwraps a JSON wrapper.
            final = jsonMode
                ? Self.finalText(rawReasoning, jsonMode: true)
                : PromptBuilder.extractPlainText(rawReasoning)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !final.isEmpty else {
            throw AIError.noValidResult(truncated: finishReason == "length")
        }
        // Cut off by max_tokens without a complete answer → rerun once at a
        // doubled budget, exactly like complete(). Without this, the object
        // finalText synthesizes from half-written fields is shown as final.
        if finishReason == "length", !Self.hasCompleteAnswer(raw, jsonMode: jsonMode) {
            DiagnosticLog.note("sse ⚠ max_tokens after \(raw.count) chars — retrying non-streaming")
            let completion = try await attempt(provider: provider, apiKey: apiKey,
                                               messages: messages, maxTokens: 8192,
                                               jsonMode: jsonMode, useLongSession: true)
            guard !completion.text.isEmpty else {
                throw AIError.noValidResult(truncated: true)
            }
            final = completion.text
        }
        DiagnosticLog.note("sse ✓ \(final.count) chars")
        if final != lastPreview {
            await MainActor.run { onDelta(Self.previewText(final, jsonMode: jsonMode)) }
        }
        return final
    }

    /// True when the streamed JSON already closed cleanly (a trailing
    /// finish_reason:length afterwards is harmless). Plain text can never be
    /// verified, so a length cut there always triggers the retry.
    private static func hasCompleteAnswer(_ raw: String, jsonMode: Bool) -> Bool {
        guard jsonMode else { return false }
        let cleaned = PromptBuilder.stripThinkingTags(PromptBuilder.stripFences(raw))
        return PromptBuilder.extractLastValidJSON(in: cleaned) != nil
    }

    // MARK: - Private

    /// One request (with response_format 400-fallback, JSON mode only) reduced
    /// to a Completion.
    private func attempt(provider: ProviderConfig, apiKey: String,
                         messages: [Message], maxTokens: Int,
                         jsonMode: Bool,
                         timeout: TimeInterval? = nil,
                         useLongSession: Bool = false) async throws -> Completion {
        do {
            return try await send(provider: provider, apiKey: apiKey, messages: messages,
                                  responseFormat: jsonMode ? .jsonObject : nil,
                                  maxTokens: maxTokens, timeout: timeout,
                                  useLongSession: useLongSession)
        } catch let AIError.http(status, _) where status == 400 && jsonMode {
            // Compatibility fallback: some strict endpoints reject response_format.
            return try await send(provider: provider, apiKey: apiKey, messages: messages,
                                  responseFormat: nil, maxTokens: maxTokens, timeout: timeout,
                                  useLongSession: useLongSession)
        }
    }

    private func send(provider: ProviderConfig, apiKey: String,
                      messages: [Message], responseFormat: ResponseFormat?,
                      maxTokens: Int?, timeout: TimeInterval?,
                      useLongSession: Bool = false) async throws -> Completion {
        let request = try makeRequest(provider: provider, apiKey: apiKey,
                                      messages: messages, responseFormat: responseFormat,
                                      maxTokens: maxTokens, timeout: timeout, stream: nil)
        DiagnosticLog.note("http → \(provider.model) json=\(responseFormat != nil) max=\(maxTokens.map(String.init) ?? "nil")")
        let started = Date()
        let (data, response): (Data, URLResponse)
        do {
            let session = useLongSession ? Self.longSession : Self.session
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            DiagnosticLog.note("http ✗ network \(error.code.rawValue) after \(Int(Date().timeIntervalSince(started) * 1000))ms")
            throw AIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            DiagnosticLog.note("http ✗ not HTTPURLResponse")
            throw AIError.malformedResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            DiagnosticLog.note("http ✗ status \(http.statusCode): \(Self.serverMessage(from: data).prefix(120))")
            throw AIError.http(status: http.statusCode, message: Self.serverMessage(from: data))
        }
        let completion = try Self.decodeResponse(data, jsonMode: responseFormat != nil)
        DiagnosticLog.note("http ✓ \(http.statusCode) in \(Int(Date().timeIntervalSince(started) * 1000))ms "
            + "finish=\(completion.finishReason ?? "nil") content=\(completion.text.count)")
        return completion
    }

    /// Decodes one chat-completions body. Shared by `send` and the non-SSE
    /// fallback of `stream`, so the reasoning-recovery rules live in ONE place:
    ///  1) final answer in content (think tags stripped);
    ///  2) JSON mode: the last valid JSON rehearsed inside reasoning_content;
    ///  3) plain mode: the cleaned answer recovered from reasoning_content.
    private static func decodeResponse(_ data: Data,
                                       jsonMode: Bool) throws -> Completion {
        let body: ResponseBody
        do {
            body = try JSONDecoder().decode(ResponseBody.self, from: data)
        } catch {
            // HTTP 200 but the body is not a valid chat-completions payload.
            DiagnosticLog.note("http ✗ body decode failed (\(data.count) bytes)")
            throw AIError.malformedResponse
        }
        let choice = body.choices?.first
        let content = PromptBuilder.stripThinkingTags(choice?.message.textContent ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty {
            return Completion(text: content, finishReason: choice?.finish_reason)
        }
        let reasoning = choice?.message.reasoningContent ?? ""
        if jsonMode, let json = PromptBuilder.extractLastValidJSON(in: reasoning) {
            return Completion(text: json, finishReason: choice?.finish_reason)
        }
        if !jsonMode, !reasoning.isEmpty {
            let recovered = PromptBuilder.extractPlainText(reasoning)
            if !recovered.isEmpty {
                return Completion(text: recovered, finishReason: choice?.finish_reason)
            }
        }
        DiagnosticLog.note("http ✓ but empty (finish=\(choice?.finish_reason ?? "nil") "
            + "reasoning=\(reasoning.count))")
        return Completion(text: "", finishReason: choice?.finish_reason)
    }

    /// Streaming preview: JSON mode shows only the growing translated value;
    /// plain mode shows the text with think-tags removed.
    private static func previewText(_ raw: String, jsonMode: Bool) -> String {
        guard jsonMode else { return PromptBuilder.stripThinkingTags(raw) }
        let translation = PartialJSONField.stringValue(for: "translation", in: raw) ?? ""
        if !translation.isEmpty { return translation }
        return PartialJSONField.stringValue(for: "corrected", in: raw) ?? ""
    }

    /// Streaming result: the complete JSON object when the stream carried one
    /// (so `PromptBuilder.parse` sees the same contract as non-streaming),
    /// otherwise the preview text for plain-text callers.
    private static func finalText(_ raw: String, jsonMode: Bool) -> String {
        guard jsonMode else {
            return PromptBuilder.stripThinkingTags(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let cleaned = PromptBuilder.stripThinkingTags(PromptBuilder.stripFences(raw))
        if let json = PromptBuilder.extractLastValidJSON(in: cleaned) { return json }
        // Fall back to whatever values were already complete — the caller's
        // parse step then decides whether it is good enough.
        let translation = PartialJSONField.stringValue(for: "translation", in: cleaned) ?? ""
        let corrected = PartialJSONField.stringValue(for: "corrected", in: cleaned) ?? ""
        if translation.isEmpty, corrected.isEmpty {
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "{\"corrected\":\"\(corrected.jsonEscaped)\","
            + "\"translation\":\"\(translation.jsonEscaped)\"}"
    }

    private func makeRequest(provider: ProviderConfig, apiKey: String,
                             messages: [Message], responseFormat: ResponseFormat?,
                             maxTokens: Int? = nil, timeout: TimeInterval? = nil,
                             stream: Bool? = nil) throws -> URLRequest {
        let trimmed = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let url = URL(string: base + "/chat/completions") else {
            throw AIError.invalidURL(provider.baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if stream == true {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if let timeout { request.timeoutInterval = timeout }
        let body = RequestBody(model: provider.model, messages: messages,
                               temperature: 0.2, responseFormat: responseFormat,
                               maxTokens: maxTokens, stream: stream)
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    /// Extracts {"error":{"message":...}} bodies produced by OpenAI-compatible servers.
    private static func serverMessage(from data: Data) -> String {
        if let body = try? JSONDecoder().decode(ResponseBody.self, from: data),
           let message = body.error?.message, !message.isEmpty {
            return message
        }
        return String(data: data.prefix(200), encoding: .utf8) ?? "未知错误"
    }
}

private extension String {
    /// Minimal JSON string escaping for the synthesized preview object.
    var jsonEscaped: String {
        var result = ""
        result.reserveCapacity(count + 8)
        for character in self {
            switch character {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if let scalar = character.unicodeScalars.first, scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.append(character)
                }
            }
        }
        return result
    }
}

import Foundation

// Bring-your-own-key cloud LLM clients. Each conforms to `LLMClient`, so the
// AnswerEngine treats them exactly like the local OllamaClient. Requests go
// straight to the provider over HTTPS with the user's own key, and responses
// are streamed so the first words appear as soon as the model produces them.

// MARK: - Google (Gemini)

public final class GeminiClient: LLMClient {
    private let apiKey: String
    private let session: URLSession
    private let baseURL: URL

    public init(apiKey: String, session: URLSession = .shared,
                baseURL: URL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!) {
        self.apiKey = apiKey
        self.session = session
        self.baseURL = baseURL
    }

    public func chat(system: String, user: String, model: String, images: [Data]) async throws -> AsyncThrowingStream<String, Error> {
        guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }

        // Accept both "gemini-2.5-flash" and the full "models/gemini-2.5-flash".
        let resource = model.contains("/") ? model : "models/\(model)"
        var components = URLComponents(
            url: baseURL.appendingPathComponent("\(resource):streamGenerateContent"),
            resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "alt", value: "sse")]
        guard let url = components?.url else { throw LLMError.modelMissing(model) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // The key travels in a header rather than the URL so it can't end up in
        // logs or error messages that quote the request URL.
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60   // longest silence tolerated mid-request

        var parts: [[String: Any]] = [["text": user]]
        for data in images {
            parts.append(["inline_data": ["mime_type": ImageFormat.mimeType(of: data),
                                          "data": data.base64EncodedString()]])
        }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": parts]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = self.session
        let finalRequest = request
        return HTTPStreaming.stream { continuation in
            let bytes = try await HTTPStreaming.open(finalRequest, session: session, model: model,
                                                      retryWhenOverloaded: true)
            var produced = false
            var stopReason: String?
            for try await line in bytes.lines {
                guard let event = HTTPStreaming.ssePayload(line) else { continue }
                if let message = HTTPStreaming.errorMessage(in: event) {
                    let code = (event["error"] as? [String: Any])?["code"] as? Int ?? 500
                    throw LLMError.api(status: code, message: message)
                }
                if let feedback = event["promptFeedback"] as? [String: Any],
                   let reason = feedback["blockReason"] as? String {
                    stopReason = "prompt blocked: \(reason)"
                }
                let candidate = (event["candidates"] as? [[String: Any]])?.first
                if let reason = candidate?["finishReason"] as? String, reason != "STOP" {
                    stopReason = "stopped: \(reason)"
                }
                let content = candidate?["content"] as? [String: Any]
                for part in content?["parts"] as? [[String: Any]] ?? [] {
                    // Skip the model's private reasoning summaries.
                    if part["thought"] as? Bool == true { continue }
                    if let text = part["text"] as? String, !text.isEmpty {
                        continuation.yield(text)
                        produced = true
                    }
                }
            }
            if !produced { throw LLMError.emptyResponse(reason: stopReason ?? "no content") }
        }
    }
}

// MARK: - OpenAI (and OpenAI-compatible endpoints)

public final class OpenAIClient: LLMClient {
    private let apiKey: String
    private let session: URLSession
    private let baseURL: URL

    public init(apiKey: String, session: URLSession = .shared,
                baseURL: URL = URL(string: "https://api.openai.com/v1")!) {
        self.apiKey = apiKey
        self.session = session
        self.baseURL = baseURL
    }

    public func chat(system: String, user: String, model: String, images: [Data]) async throws -> AsyncThrowingStream<String, Error> {
        guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }

        var request = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60   // longest silence tolerated mid-request

        // Vision: user content becomes an array of text + image_url parts.
        let userContent: Any
        if images.isEmpty {
            userContent = user
        } else {
            var parts: [[String: Any]] = [["type": "text", "text": user]]
            for data in images {
                let url = "data:\(ImageFormat.mimeType(of: data));base64,\(data.base64EncodedString())"
                parts.append(["type": "image_url", "image_url": ["url": url]])
            }
            userContent = parts
        }
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": userContent],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = self.session
        let finalRequest = request
        return HTTPStreaming.stream { continuation in
            let bytes = try await HTTPStreaming.open(finalRequest, session: session, model: model,
                                                      retryWhenOverloaded: true)
            var produced = false
            var stopReason: String?
            for try await line in bytes.lines {
                guard let event = HTTPStreaming.ssePayload(line) else { continue }
                if let message = HTTPStreaming.errorMessage(in: event) {
                    throw LLMError.api(status: 500, message: message)
                }
                let choice = (event["choices"] as? [[String: Any]])?.first
                if let reason = choice?["finish_reason"] as? String, reason != "stop" {
                    stopReason = "stopped: \(reason)"
                }
                let delta = choice?["delta"] as? [String: Any]
                // `refusal` carries the model's own explanation when it declines.
                for key in ["content", "refusal"] {
                    if let text = delta?[key] as? String, !text.isEmpty {
                        continuation.yield(text)
                        produced = true
                    }
                }
            }
            if !produced { throw LLMError.emptyResponse(reason: stopReason ?? "no content") }
        }
    }
}

// MARK: - Anthropic (Claude)

/// Anthropic Messages API over raw HTTP (there is no official Swift SDK),
/// streamed as Server-Sent Events.
public final class AnthropicClient: LLMClient {
    private let apiKey: String
    private let session: URLSession
    private let baseURL: URL

    public init(apiKey: String, session: URLSession = .shared,
                baseURL: URL = URL(string: "https://api.anthropic.com/v1")!) {
        self.apiKey = apiKey
        self.session = session
        self.baseURL = baseURL
    }

    public func chat(system: String, user: String, model: String, images: [Data]) async throws -> AsyncThrowingStream<String, Error> {
        guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }

        var request = URLRequest(url: baseURL.appendingPathComponent("messages"))
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.timeoutInterval = 60   // longest silence tolerated mid-request

        var content: [[String: Any]] = images.map { data in
            ["type": "image",
             "source": ["type": "base64", "media_type": ImageFormat.mimeType(of: data),
                        "data": data.base64EncodedString()]]
        }
        content.append(["type": "text", "text": user])

        let body: [String: Any] = [
            "model": model,
            // A ceiling, not a target. Roomy enough that models which reason
            // before answering still have space left for the answer itself.
            "max_tokens": 16000,
            "stream": true,
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = self.session
        let finalRequest = request
        return HTTPStreaming.stream { continuation in
            let bytes = try await HTTPStreaming.open(finalRequest, session: session, model: model,
                                                      retryWhenOverloaded: true)
            var produced = false
            var stopReason: String?
            for try await line in bytes.lines {
                guard let event = HTTPStreaming.ssePayload(line) else { continue }
                switch event["type"] as? String {
                case "content_block_delta":
                    let delta = event["delta"] as? [String: Any]
                    if delta?["type"] as? String == "text_delta",
                       let text = delta?["text"] as? String, !text.isEmpty {
                        continuation.yield(text)
                        produced = true
                    }
                case "message_delta":
                    let delta = event["delta"] as? [String: Any]
                    if let reason = delta?["stop_reason"] as? String { stopReason = reason }
                case "error":
                    let message = (event["error"] as? [String: Any])?["message"] as? String
                    throw LLMError.api(status: 500, message: message ?? "The stream was interrupted.")
                default:
                    break
                }
            }
            if !produced {
                // A safety refusal is a normal HTTP 200 with no text.
                let reason = stopReason == "refusal" ? "the model declined this request"
                                                     : "stopped: \(stopReason ?? "no content")"
                throw LLMError.emptyResponse(reason: reason)
            }
        }
    }
}

// MARK: - Factory

public enum LLMClientFactory {
    /// Build the client for the active provider. Cloud providers use the stored
    /// API key; Ollama uses the local endpoint.
    public static func make(for settings: Settings) -> LLMClient {
        switch settings.provider {
        case .ollama:
            return OllamaClient(baseURL: ModelCatalog.ollamaBaseURL, think: settings.localModelThinking,
                                alwaysThink: settings.modelsThatMustThink)
        case .openai:
            return OpenAIClient(apiKey: settings.apiKey(for: .openai))
        case .anthropic:
            return AnthropicClient(apiKey: settings.apiKey(for: .anthropic))
        case .gemini:
            return GeminiClient(apiKey: settings.apiKey(for: .gemini))
        }
    }
}

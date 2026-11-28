import Foundation

public final class OllamaClient: LLMClient {
    private let baseURL: URL
    private let session: URLSession
    private let think: Bool
    private let alwaysThink: Set<String>

    /// - Parameters:
    ///   - think: Whether reasoning models (qwen3, deepseek-r1, …) may "think"
    ///     before answering. Off by default: thinking can add many seconds of
    ///     silence before the first word, which defeats a live assistant.
    ///   - alwaysThink: Models that are never asked not to think, because they
    ///     ignore the request and spill their reasoning into the answer.
    public init(baseURL: URL = URL(string: "http://localhost:11434")!,
                session: URLSession = .shared,
                think: Bool = false,
                alwaysThink: Set<String> = []) {
        self.baseURL = baseURL
        self.session = session
        self.think = think
        self.alwaysThink = alwaysThink
    }

    public func chat(system: String, user: String, model: String, images: [Data]) async throws -> AsyncThrowingStream<String, Error> {
        var userMessage: [String: Any] = ["role": "user", "content": user]
        if !images.isEmpty {
            userMessage["images"] = images.map { $0.base64EncodedString() }
        }
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [
                ["role": "system", "content": system],
                userMessage
            ]
        ]
        // Without `think`, a reasoning model uses its own default (it thinks).
        let plainRequest = try makeRequest(body)
        if !think, !alwaysThink.contains(model) { body["think"] = false }
        let request = try makeRequest(body)

        let session = self.session
        return HTTPStreaming.stream { continuation in
            let bytes: URLSession.AsyncBytes
            do {
                do {
                    bytes = try await HTTPStreaming.open(request, session: session, model: model)
                } catch LLMError.api(let status, let message)
                            where status == 400 && message.lowercased().contains("think") {
                    // Older Ollama builds reject `think` for models that can't
                    // reason; the request is fine without it.
                    bytes = try await HTTPStreaming.open(plainRequest, session: session, model: model)
                }
            } catch let error as URLError where Self.isConnectionFailure(error) {
                throw LLMError.notRunning
            }

            // One JSON object per line; `message.content` carries the next piece
            // of the answer (reasoning arrives separately in `message.thinking`).
            var produced = false
            var stopReason: String?
            for try await line in bytes.lines {
                guard let data = line.data(using: .utf8),
                      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                if let message = HTTPStreaming.errorMessage(in: object) {
                    throw LLMError.api(status: 500, message: message)
                }
                if let message = object["message"] as? [String: Any],
                   let content = message["content"] as? String, !content.isEmpty {
                    continuation.yield(content)
                    produced = true
                }
                if object["done"] as? Bool == true {
                    stopReason = object["done_reason"] as? String
                    break
                }
            }
            // e.g. a reasoning model that used up its whole budget thinking.
            if !produced {
                throw LLMError.emptyResponse(reason: stopReason.map { "stopped: \($0)" } ?? "no content")
            }
        }
    }

    /// Have Ollama load `model` into memory now. A model that has been idle is
    /// unloaded, and loading it again takes seconds — time better spent before
    /// the first question than on it. Does nothing useful, and no harm, if the
    /// model isn't installed or Ollama isn't running.
    public func preload(model: String) async {
        // A chat request without messages means "just load the model".
        guard let request = try? makeRequest(["model": model, "messages": [[String: Any]]()]) else { return }
        _ = try? await session.data(for: request)
    }

    private func makeRequest(_ body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Loading a large model into memory can take a minute or more before
        // the first byte arrives.
        request.timeoutInterval = 300
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func isConnectionFailure(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost: return true
        default: return false
        }
    }
}

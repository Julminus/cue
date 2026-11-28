import Foundation

/// Shared plumbing for the streaming LLM clients: open a request, turn a failed
/// status into a meaningful `LLMError`, and wrap a producer in a cancellable
/// `AsyncThrowingStream`.
enum HTTPStreaming {
    /// Send `request` and return the response body as a byte stream. For a
    /// non-2xx status the (small) error body is read and converted to an
    /// `LLMError` that carries the provider's own explanation.
    ///
    /// - Parameter retryWhenOverloaded: Cloud providers answer 5xx when a model
    ///   is briefly over capacity ("experiencing high demand"). That usually
    ///   clears within a moment, so the request is tried once more before
    ///   giving up. Nothing has been streamed yet at this point, so a retry
    ///   can't duplicate output.
    static func open(_ request: URLRequest, session: URLSession, model: String,
                     retryWhenOverloaded: Bool = false) async throws -> URLSession.AsyncBytes {
        var attemptsLeft = retryWhenOverloaded ? 2 : 1
        while true {
            attemptsLeft -= 1
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  !(200...299).contains(http.statusCode) else { return bytes }

            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 32_768 { break }
            }
            if attemptsLeft > 0, [500, 502, 503, 504, 529].contains(http.statusCode) {
                try await Task.sleep(nanoseconds: 900_000_000)
                continue
            }
            throw error(status: http.statusCode, body: body, model: model)
        }
    }

    /// Map a failed HTTP status (+ body) to an `LLMError`.
    static func error(status: Int, body: Data, model: String) -> LLMError {
        let message = errorMessage(in: body)
        // Every provider answers 404 when it can't serve the requested model —
        // because the name is unknown, or because the model has been retired.
        // Their explanation says which, so it is kept.
        if status == 404 {
            return message.map { .modelUnavailable(model: model, detail: $0) } ?? .modelMissing(model)
        }
        if let message { return .api(status: status, message: message) }
        return .http(status)
    }

    /// Pull the human-readable message out of a provider error body. Handles
    /// `{"error": "…"}` (Ollama), `{"error": {"message": "…"}}` (OpenAI, Gemini,
    /// Anthropic) and the same wrapped in a one-element array (Gemini streams).
    static func errorMessage(in body: Data) -> String? {
        guard !body.isEmpty, var json = try? JSONSerialization.jsonObject(with: body) else { return nil }
        if let array = json as? [Any], let first = array.first { json = first }
        guard let object = json as? [String: Any] else { return nil }
        return errorMessage(in: object)
    }

    static func errorMessage(in object: [String: Any]) -> String? {
        var message: String?
        if let text = object["error"] as? String {
            message = text
        } else if let error = object["error"] as? [String: Any] {
            message = error["message"] as? String
        } else if object["type"] as? String == "error" {
            message = object["message"] as? String
        }
        guard let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed.count > 400 ? String(trimmed.prefix(400)) + "…" : trimmed
    }

    /// The JSON payload of a Server-Sent-Events `data:` line, or nil for any
    /// other line (event names, comments, keep-alives, the `[DONE]` sentinel).
    static func ssePayload(_ line: String) -> [String: Any]? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard payload.first == "{", let data = payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Wrap an async producer in a stream. Cancelling or abandoning the stream
    /// cancels the producer (and with it the underlying network request).
    static func stream(
        _ produce: @escaping @Sendable (AsyncThrowingStream<String, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await produce(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Detects the real format of image bytes so cloud APIs are told the truth
/// about what they are being sent (a JPEG labelled "image/png" is rejected by
/// some providers).
public enum ImageFormat {
    public static func mimeType(of data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.count >= 12, bytes[0...3].elementsEqual([0x52, 0x49, 0x46, 0x46]),
           bytes[8...11].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "image/webp" }
        return "image/png"
    }
}

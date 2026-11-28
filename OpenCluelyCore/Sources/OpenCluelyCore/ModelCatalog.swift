import Foundation

/// A model a provider offers.
public struct ModelInfo: Equatable, Sendable, Identifiable {
    /// The exact name to send to the provider.
    public let id: String
    /// Whether the model accepts images (screenshots, uploaded pictures).
    public let supportsVision: Bool
    /// Size on disk in bytes, when the provider reports it (local models); else 0.
    public let size: Int64

    public init(id: String, supportsVision: Bool, size: Int64 = 0) {
        self.id = id
        self.supportsVision = supportsVision
        self.size = size
    }
}

/// Asks a provider which models it actually has, so the app offers real choices
/// instead of guessing names that may not exist for that provider or account.
public enum ModelCatalog {
    public static let ollamaBaseURL = URL(string: "http://127.0.0.1:11434")!

    /// The chat models available from `provider`. Throws an `LLMError` when the
    /// provider can't be reached or rejects the key.
    public static func models(for provider: Provider, apiKey: String,
                              session: URLSession = .shared) async throws -> [ModelInfo] {
        switch provider {
        case .ollama:
            var request = URLRequest(url: ollamaBaseURL.appendingPathComponent("api/tags"))
            request.timeoutInterval = 5
            do {
                return parseOllama(try await fetch(request, session: session))
            } catch is URLError {
                throw LLMError.notRunning
            }
        case .gemini:
            guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }
            var request = URLRequest(url: URL(string:
                "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            return parseGemini(try await fetch(request, session: session))
        case .openai:
            guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            return parseOpenAI(try await fetch(request, session: session))
        case .anthropic:
            guard !apiKey.isEmpty else { throw LLMError.missingAPIKey }
            var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1000")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            return parseAnthropic(try await fetch(request, session: session))
        }
    }

    private static func fetch(_ request: URLRequest, session: URLSession) async throws -> Data {
        var request = request
        if request.timeoutInterval > 20 { request.timeoutInterval = 20 }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let message = HTTPStreaming.errorMessage(in: data) {
                throw LLMError.api(status: http.statusCode, message: message)
            }
            throw LLMError.http(http.statusCode)
        }
        return data
    }

    // MARK: - Parsing (pure, unit-tested)

    static func parseOllama(_ data: Data) -> [ModelInfo] {
        entries(in: data, key: "models").compactMap { entry -> ModelInfo? in
            guard let name = entry["name"] as? String else { return nil }
            let lowered = name.lowercased()
            let size = (entry["size"] as? NSNumber)?.int64Value ?? 0
            if let capabilities = entry["capabilities"] as? [String] {
                // Newer Ollama versions say exactly what each model can do.
                guard capabilities.contains("completion") else { return nil }   // e.g. embedding models
                return ModelInfo(id: name, supportsVision: capabilities.contains("vision"), size: size)
            }
            // Older versions don't. Leave out the well-known embedding-only
            // families (they can't chat, and being tiny they would otherwise be
            // picked as the lightest model), and recognise vision models by name.
            if ["embed", "bge-", "minilm"].contains(where: lowered.contains) { return nil }
            let visionHints = ["llava", "vision", "moondream", "minicpm", "vl", "pixtral"]
            return ModelInfo(id: name, supportsVision: visionHints.contains { lowered.contains($0) }, size: size)
        }.sorted(by: naturalOrder)
    }

    static func parseGemini(_ data: Data) -> [ModelInfo] {
        // Everything that isn't a general chat model: speech, image generation,
        // embeddings, robotics, computer-use, and other special-purpose variants.
        let excluded = ["tts", "image", "embedding", "robotics", "computer-use", "transcribe",
                        "audio", "live", "customtools", "banana"]
        return entries(in: data, key: "models").compactMap { entry -> ModelInfo? in
            guard let name = entry["name"] as? String,
                  let methods = entry["supportedGenerationMethods"] as? [String],
                  methods.contains("generateContent") else { return nil }
            let id = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            guard id.hasPrefix("gemini-"), !excluded.contains(where: id.contains) else { return nil }
            return ModelInfo(id: id, supportsVision: true)
        }.sorted(by: naturalOrder)
    }

    static func parseOpenAI(_ data: Data) -> [ModelInfo] {
        let prefixes = ["gpt-", "o1", "o3", "o4", "chatgpt-"]
        let excluded = ["audio", "realtime", "tts", "transcribe", "image", "embedding", "moderation",
                        "instruct", "search", "whisper", "dall-e", "codex"]
        return entries(in: data, key: "data").compactMap { entry -> ModelInfo? in
            guard let id = entry["id"] as? String,
                  prefixes.contains(where: id.hasPrefix),
                  !excluded.contains(where: id.contains) else { return nil }
            return ModelInfo(id: id, supportsVision: !id.hasPrefix("gpt-3.5"))
        }.sorted(by: naturalOrder)
    }

    static func parseAnthropic(_ data: Data) -> [ModelInfo] {
        entries(in: data, key: "data").compactMap { entry -> ModelInfo? in
            guard let id = entry["id"] as? String, id.hasPrefix("claude-") else { return nil }
            return ModelInfo(id: id, supportsVision: true)
        }.sorted(by: naturalOrder)
    }

    private static func entries(in data: Data, key: String) -> [[String: Any]] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return object[key] as? [[String: Any]] ?? []
    }

    /// Alphabetical, but with numbers compared as numbers ("gpt-5" before "gpt-10").
    private static func naturalOrder(_ a: ModelInfo, _ b: ModelInfo) -> Bool {
        a.id.localizedStandardCompare(b.id) == .orderedAscending
    }

    // MARK: - Choosing a model

    /// The model to actually use: `saved` if the provider has it, otherwise a
    /// suitable one it does have. Returns `saved` unchanged when the catalog is
    /// empty (nothing better is known).
    ///
    /// When sizes are known (local models) the replacement is the smallest one:
    /// it loads fastest and is the safest fit for the Mac's memory, which is
    /// what a live assistant needs from a model nobody explicitly chose.
    public static func resolve(saved: String, in models: [ModelInfo], needsVision: Bool = false) -> String {
        let candidates = needsVision ? models.filter(\.supportsVision) : models
        if candidates.contains(where: { $0.id == saved }) { return saved }
        let sized = candidates.filter { $0.size > 0 }
        if let smallest = sized.min(by: { $0.size < $1.size }) { return smallest.id }
        return candidates.first?.id ?? saved
    }
}

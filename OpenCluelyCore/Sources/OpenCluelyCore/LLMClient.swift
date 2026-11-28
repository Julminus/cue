import Foundation

public enum LLMError: Error, Equatable {
    /// The local Ollama server could not be reached.
    case notRunning
    /// The provider has no model with this name.
    case modelMissing(String)
    /// The provider won't serve this model, and said why (unknown name,
    /// retired, not available to this account…).
    case modelUnavailable(model: String, detail: String)
    /// A non-success HTTP status that came with no explanation.
    case http(Int)
    /// A non-success response that came with an explanation from the provider.
    case api(status: Int, message: String)
    /// A cloud provider is selected but no API key has been saved for it.
    case missingAPIKey
    /// The request succeeded but produced no text (blocked, refused, or cut off).
    case emptyResponse(reason: String)
}

extension LLMError {
    /// The model name, when the failure is that the provider can't use it.
    public var unusableModel: String? {
        switch self {
        case .modelMissing(let model), .modelUnavailable(let model, _): return model
        default: return nil
        }
    }
}

public protocol LLMClient: Sendable {
    func chat(system: String, user: String, model: String, images: [Data]) async throws -> AsyncThrowingStream<String, Error>
}

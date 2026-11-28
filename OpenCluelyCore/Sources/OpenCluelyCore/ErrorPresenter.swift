import Foundation

/// Turns a failure into one line the user can act on: which provider had the
/// problem, what went wrong, and what to do about it.
public enum ErrorPresenter {
    public static func message(for error: Error, provider: Provider, model: String) -> String {
        let name = provider.shortName
        let isLocal = provider == .ollama

        if let error = error as? LLMError {
            switch error {
            case .notRunning:
                return "Ollama isn't running. Open the Ollama app (or run “ollama serve” in Terminal), then try again."
            case .modelMissing(let missing):
                return isLocal
                    ? "Ollama doesn't have the model “\(missing)”. Pick an installed model from the model menu, or run: ollama pull \(missing)"
                    : "\(name) has no model called “\(missing)”. Pick another one from the model menu or in Settings ▸ Provider."
            case .modelUnavailable(let model, let detail):
                return isLocal
                    ? "Ollama doesn't have the model “\(model)”. Pick an installed model from the model menu, or run: ollama pull \(model)"
                    : "\(name) can't use the model “\(model)”. Pick another one from the model menu or in Settings ▸ Provider. — \(detail)"
            case .missingAPIKey:
                return "No \(name) API key yet. Add it in Settings ▸ Provider."
            case .emptyResponse(let reason):
                return "\(name) returned no text (\(reason)). Try rephrasing, or pick a different model."
            case .http(let status):
                return describe(status: status, detail: nil, name: name, isLocal: isLocal)
            case .api(let status, let message):
                return describe(status: status, detail: message, name: name, isLocal: isLocal)
            }
        }

        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet:
                return isLocal ? "Couldn't reach Ollama on this Mac."
                               : "No internet connection — \(name) can't be reached."
            case .timedOut:
                return isLocal
                    ? "Ollama took too long to respond. A large model may still be loading — try again, or pick a smaller model."
                    : "\(name) took too long to respond. Try again."
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .dnsLookupFailed:
                return isLocal ? "Lost the connection to Ollama. Make sure it is still running."
                               : "Couldn't reach \(name). Check your internet connection."
            default:
                break
            }
        }
        return "\(name) error: \(error.localizedDescription)"
    }

    private static func describe(status: Int, detail: String?, name: String, isLocal: Bool) -> String {
        let suffix = detail.map { " — \($0)" } ?? ""
        switch status {
        case 401, 403:
            return "\(name) rejected the API key (HTTP \(status)). Check it in Settings ▸ Provider.\(suffix)"
        case 429:
            return "\(name) rate limit or quota reached (HTTP 429). Wait a moment, or check your plan.\(suffix)"
        case 500...599:
            return isLocal
                ? "Ollama failed to run the model (HTTP \(status))\(suffix)"
                : "\(name) is having trouble right now (HTTP \(status)). Try again shortly.\(suffix)"
        default:
            return "\(name) refused the request (HTTP \(status))\(suffix)"
        }
    }
}

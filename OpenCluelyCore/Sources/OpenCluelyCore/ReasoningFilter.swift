import Foundation

/// Keeps a model's private reasoning out of the answer.
///
/// Local reasoning models (qwen3, deepseek-r1, …) think out loud before they
/// answer. Ollama normally hands that reasoning over separately, but not
/// always: some models ignore a request not to think and write the reasoning
/// straight into the answer, ending it with `</think>`; older servers pass a
/// whole `<think>…</think>` block through untouched. Either way the user asked
/// a question and should see the answer, not the deliberation.
///
/// Feed it the streamed text piece by piece; it returns the answer so far.
public struct ReasoningFilter: Sendable {
    private var raw = ""

    /// True once reasoning has been found in the text (and left out).
    public private(set) var foundReasoning = false

    public init() {}

    /// Add the next piece of streamed text. Returns the whole answer so far —
    /// not a delta, because discovering a `</think>` means everything shown
    /// before it turns out to have been reasoning and must be withdrawn.
    public mutating func append(_ text: String) -> String {
        raw += text

        // Everything up to the last closing tag was reasoning.
        if let close = raw.range(of: "</think>", options: .backwards) {
            foundReasoning = true
            return String(raw[close.upperBound...].drop(while: \.isWhitespace))
        }
        // An opening tag with no close yet: still reasoning, nothing to show.
        let body = raw.drop(while: \.isWhitespace)
        if body.hasPrefix("<think>") {
            foundReasoning = true
            return ""
        }
        // The opening tag may itself arrive in pieces ("<th", "ink>").
        if !body.isEmpty, "<think>".hasPrefix(body) { return "" }
        return raw
    }
}

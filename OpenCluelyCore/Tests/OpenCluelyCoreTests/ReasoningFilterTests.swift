import Testing
@testable import OpenCluelyCore

/// Run pieces of streamed text through the filter; returns what the answer
/// looked like after each piece.
private func stream(_ pieces: [String]) -> (shown: [String], foundReasoning: Bool) {
    var filter = ReasoningFilter()
    let shown = pieces.map { filter.append($0) }
    return (shown, filter.foundReasoning)
}

struct ReasoningFilterTests {

    @Test func ordinaryAnswersPassThroughUntouched() {
        let result = stream(["A hash map ", "stores key-value pairs.\n", "```python\nd = {}\n```"])
        #expect(result.shown.last == "A hash map stores key-value pairs.\n```python\nd = {}\n```")
        #expect(result.shown[0] == "A hash map ")
        #expect(!result.foundReasoning)
    }

    /// What qwen3:4b does when asked not to think: reasons anyway, straight
    /// into the answer, then closes a tag it never opened.
    @Test func reasoningWithoutAnOpeningTagIsWithdrawnWhenItEnds() {
        let result = stream(["We are given a conceptual question. ", "Let me draft two sentences.\n",
                             "</think>", "\n\nA process ", "has its own memory."])
        #expect(result.shown[1].contains("Let me draft"))      // nothing marks it as reasoning yet
        #expect(result.shown[2] == "")                         // …until the tag: all of it is withdrawn
        #expect(result.shown.last == "A process has its own memory.")
        #expect(result.foundReasoning)
    }

    /// What older servers do: pass the whole block through.
    @Test func aTaggedReasoningBlockIsNeverShown() {
        let result = stream(["<think>", "The user wants a sum. 17+25=42.", "</think>\n", "42"])
        #expect(result.shown == ["", "", "", "42"])
        #expect(result.foundReasoning)
    }

    @Test func tagsSplitAcrossPiecesAreStillRecognised() {
        let result = stream(["<th", "ink>hmm", "</thi", "nk>", "Yes."])
        #expect(result.shown[0] == "")
        #expect(result.shown[1] == "")
        #expect(result.shown.last == "Yes.")
    }

    @Test func leadingWhitespaceBeforeTheBlockIsTolerated() {
        #expect(stream(["\n\n<think>plan</think>\n\nDone."]).shown.last == "Done.")
    }

    @Test func textThatMerelyStartsLikeATagIsKept() {
        // "<" followed by something that is not "think>" is an answer, not reasoning.
        let result = stream(["<", "b>bold</b> is HTML"])
        #expect(result.shown.last == "<b>bold</b> is HTML")
        #expect(!result.foundReasoning)
    }
}

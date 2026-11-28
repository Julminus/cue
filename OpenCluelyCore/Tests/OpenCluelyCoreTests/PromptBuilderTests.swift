import Testing
@testable import OpenCluelyCore

private let coding = Mode(id: "coding-interview", name: "Coding Interview", systemPrompt: "CODING PROMPT")
private let general = Mode(id: "general", name: "General", systemPrompt: "")

@Test func modePromptIncludedInSystem() {
    let p = PromptBuilder.build(mode: coding, userText: "solve this", contextText: nil)
    #expect(p.system.contains("CODING PROMPT"))
}

@Test func generalModeStillHasBaselineSystem() {
    let p = PromptBuilder.build(mode: general, userText: "hi", contextText: nil)
    #expect(!p.system.isEmpty)
}

@Test func contextIncludedInUser() {
    let p = PromptBuilder.build(mode: coding, userText: "what's the answer?", contextText: "Two Sum problem")
    #expect(p.user.contains("Two Sum problem"))
    #expect(p.user.contains("what's the answer?"))
}

@Test func noContextUserIsJustUserText() {
    let p = PromptBuilder.build(mode: coding, userText: "just this", contextText: nil)
    #expect(p.user == "just this")
}

@Test func emptyContextTreatedAsNoContext() {
    let p = PromptBuilder.build(mode: coding, userText: "q", contextText: "")
    #expect(p.user == "q")
}

@Test func transcriptContextExplainsTheSpeakerLabels() {
    let p = PromptBuilder.build(mode: general, userText: "Answer the latest question.",
                                contextText: "Them: What is a hash map?\nMe: Good question.",
                                contextKind: .transcript)
    #expect(p.user.contains("Them: What is a hash map?"))
    #expect(p.user.contains("\"Them:\""))
    // …and which lines are Cue's own earlier answers.
    #expect(p.user.contains("\"Cue:\""))
    #expect(p.user.contains("microphone"))
    #expect(p.user.contains("Answer the latest question."))
}

@Test func screenContextIsLabelledAsOCR() {
    let p = PromptBuilder.build(mode: general, userText: "Solve it.",
                                contextText: "Two Sum: given an array…", contextKind: .screen)
    #expect(p.user.contains("OCR"))
    #expect(p.user.contains("Two Sum: given an array…"))
}

/// The overlay shows Markdown, not LaTeX: `$O(n)$` would appear exactly as typed.
@Test func asksForPlainTextMaths() {
    let p = PromptBuilder.build(mode: general, userText: "What is the complexity of quicksort?", contextText: nil)
    #expect(p.system.contains("never LaTeX"))
}

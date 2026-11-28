public enum PromptBuilder {
    /// The overlay renders Markdown but not LaTeX, hence the last sentence:
    /// without it models write `$O(n)$`, which is shown as typed.
    static let baseline = "You are Cue, a concise technical interview assistant. Answer directly and correctly. Show code when relevant. Format with Markdown; write maths in plain text such as O(n log n), never LaTeX."

    /// What the attached context is, so the model is told how to read it.
    public enum ContextKind: Sendable {
        case generic      // an attached file or other plain text
        case transcript   // the live conversation, speaker-labelled
        case screen       // text read off the user's screen by OCR
    }

    public static func build(mode: Mode, userText: String, contextText: String?,
                             contextKind: ContextKind = .generic) -> (system: String, user: String) {
        let system: String
        if mode.systemPrompt.isEmpty {
            system = baseline
        } else {
            system = baseline + "\n\n" + mode.systemPrompt
        }

        let user: String
        if let ctx = contextText, !ctx.isEmpty {
            switch contextKind {
            case .generic:
                user = "Context:\n\(ctx)\n\nQuestion: \(userText)"
            case .transcript:
                user = """
                Live transcript of the conversation so far, oldest first. Lines starting with \
                "Them:" were heard through the computer's audio (the interviewer or other \
                participants). Lines starting with "Me:" came from my own microphone. It was \
                produced by speech recognition, so read past small transcription mistakes. \
                A line starting with "\(ConversationTranscript.answerLabel):" is an answer you gave me at \
                that point (shortened); I have seen it and may have said it out loud.

                \(ctx)

                Request: \(userText)
                """
            case .screen:
                user = """
                Text read from my screen by OCR (layout is lost and a few characters may be wrong):

                \(ctx)

                Request: \(userText)
                """
            }
        } else {
            user = userText
        }
        return (system, user)
    }
}

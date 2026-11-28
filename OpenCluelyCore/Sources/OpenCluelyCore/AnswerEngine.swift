import Foundation

public enum AnswerContext {
    case none
    /// Plain attached text, e.g. the contents of an uploaded file.
    case text(String)
    case image(Data)
    /// The live, speaker-labelled conversation transcript.
    case transcript(String)
    /// Text read off the user's screen by OCR.
    case screen(String)
}

public final class AnswerEngine {
    private let client: LLMClient
    private let modes: ModesManager
    private let settings: Settings

    public init(client: LLMClient, modes: ModesManager, settings: Settings) {
        self.client = client
        self.modes = modes
        self.settings = settings
    }

    /// Stream an answer.
    ///
    /// - Parameter inferStyleFromContext: Pass `true` when `userText` is a canned
    ///   instruction ("answer the latest question", "solve what's on screen") and
    ///   the real question lives in the context. The model is then asked to work
    ///   out the question type itself, instead of the type being guessed from an
    ///   instruction that says nothing about it.
    public func answer(userText: String, context: AnswerContext,
                       inferStyleFromContext: Bool = false) -> AsyncThrowingStream<String, Error> {
        let mode = modes.activeMode
        let contextText: String?
        var contextKind = PromptBuilder.ContextKind.generic
        let images: [Data]
        let model: String
        switch context {
        case .none:
            contextText = nil; images = []; model = settings.textModel
        case .text(let t):
            contextText = t; images = []; model = settings.textModel
        case .transcript(let t):
            contextText = t; contextKind = .transcript; images = []; model = settings.textModel
        case .screen(let t):
            contextText = t; contextKind = .screen; images = []; model = settings.textModel
        case .image(let d):
            contextText = nil; images = [d]; model = settings.visionModel
        }
        let prompt = PromptBuilder.build(mode: mode, userText: userText,
                                         contextText: contextText, contextKind: contextKind)

        var system = prompt.system

        // Adapt the answer style to the question type so behavioral/resume
        // questions get a conversational answer even in a coding-focused Mode.
        if inferStyleFromContext {
            system += "\n\n" + QuestionKind.adaptiveDirective
        } else if case .image = context {
            // An image with a typed question: let the question speak for itself.
        } else {
            system += "\n\n" + QuestionKind.classify(userText).styleDirective
        }

        // Always prepend the user's persistent reference materials (resume,
        // project notes) so the model can answer resume/project questions.
        let materials = settings.referenceMaterials.trimmingCharacters(in: .whitespacesAndNewlines)
        if !materials.isEmpty {
            system = "Reference material about the user (their resume / projects). "
                   + "Use it when relevant:\n\(materials)\n\n" + system
        }
        let client = self.client
        let finalSystem = system
        let finalUser = prompt.user

        // Cancelling the returned stream cancels the provider request too.
        return HTTPStreaming.stream { continuation in
            let stream = try await client.chat(system: finalSystem, user: finalUser,
                                               model: model, images: images)
            for try await token in stream { continuation.yield(token) }
        }
    }
}

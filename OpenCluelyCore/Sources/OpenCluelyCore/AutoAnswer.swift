import Foundation

/// Answering without being asked: while Listen is on, the moment the other
/// side of the conversation stops talking, the model is asked for an answer —
/// no keypress needed.
///
/// Not everything said needs one. Two things keep the answers worth reading:
/// what was heard is checked first, so that an "okay" or "mm-hm" doesn't cost a
/// request at all (`isWorthAnswering`), and the model is told how to say that
/// there is nothing to answer (`request`), which is then recognised in its
/// reply (`verdict`, `isDecline`) and never shown.
///
/// Each request is about what is NEW: the transcript it is given marks where
/// the part not yet answered begins. That way a later remark ("take your
/// time") is judged by itself and can't take the place of the question before
/// it, whose own answer may still be on its way.
public enum AutoAnswer {
    /// What the model is asked, with the conversation transcript as context.
    public static let request = """
        They have just stopped talking. The transcript has a line "\(ConversationTranscript.unansweredMarker)": \
        what was said below that line is new; everything above it has already been dealt with and is only background. \
        Answer the question, or do the task, that they put to me below the line, so that I can reply straight away. \
        It may finish a sentence that began above the line; if they ask several things, lead with the latest. \
        Build on your earlier answers rather than repeating them. \
        If nothing below the line calls for a reply from me — a bare acknowledgement such as "okay" or "got it", \
        small talk, filler, or a sentence that is obviously unfinished — reply with exactly \(nothingToAnswer) \
        and nothing else.
        """

    /// The model's reply when what they said needs no answer. Deliberately not
    /// a phrase: a phrase gets reworded or translated, a token is copied.
    public static let nothingToAnswer = "NO_ANSWER"

    public enum Verdict: Equatable, Sendable {
        /// Too little of the reply has arrived to tell.
        case undecided
        /// The model found nothing to answer.
        case nothingToAnswer
        /// A real answer.
        case answer
    }

    /// Judge a reply while it streams in, from what has arrived so far.
    ///
    /// `NO_ANSWER` at the start settles it at once. A model may also say the
    /// same thing in its own words ("No answer is needed."); such a reply is
    /// short, so one that opens that way is only judged once it has ended —
    /// or has grown too long to be anything but an answer.
    /// - Parameter isComplete: The reply has ended; nothing more will arrive.
    public static func verdict(on reply: String, isComplete: Bool = false) -> Verdict {
        let text = withoutLabel(reply)
        // Past any opening quotes or Markdown.
        let body = text.drop { !$0.isLetter && !$0.isNumber }
        if body.hasPrefix(nothingToAnswer) { return .nothingToAnswer }

        let soFar = essence(text)
        if soFar.isEmpty {
            // Nothing but punctuation or formatting yet (an opening code fence,
            // say) — or the start of a "Cue:" label copied from the transcript.
            let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return isComplete && hasContent ? .answer : .undecided
        }
        if declineOpenings.contains(where: soFar.hasPrefix) {
            if text.count > longestDecline { return .answer }
            return isComplete ? .nothingToAnswer : .undecided
        }
        // "No" could still turn into one of them — or be the whole answer.
        let couldStillDecline = declineOpenings.contains { $0.hasPrefix(soFar) }
            || essence(ConversationTranscript.answerLabel).hasPrefix(soFar) && !text.contains(":")
        if couldStillDecline { return isComplete ? .answer : .undecided }
        return .answer
    }

    /// Whether a reply that has ended says there is nothing to answer — at
    /// its start (`verdict`), or after some preamble that ends in the token.
    public static func isDecline(_ reply: String) -> Bool {
        verdict(on: reply, isComplete: true) == .nothingToAnswer || reply.contains(nothingToAnswer)
    }

    /// The reply without a leading "Cue:" — the transcript labels the model's
    /// earlier answers that way, and some models copy the label.
    public static func withoutLabel(_ reply: String) -> String {
        let trimmed = reply.drop(while: \.isWhitespace)
        let label = ConversationTranscript.answerLabel + ":"
        guard trimmed.lowercased().hasPrefix(label.lowercased()) else { return reply }
        return String(trimmed.dropFirst(label.count).drop(while: \.isWhitespace))
    }

    /// Whether what the other side said since the last answer is worth asking
    /// the model about. Acknowledgements and fillers are not, however many of
    /// them are strung together; anything phrased as a question or a request is.
    public static func isWorthAnswering(_ heard: String) -> Bool {
        let words = EchoDetector.words(heard)
        guard !words.isEmpty else { return false }
        if heard.contains("?") || heard.contains("？") { return true }
        if words.contains(where: askWords.contains) { return true }
        // Chinese, Japanese and Korean aren't written with spaces, so a whole
        // sentence counts as one "word": go by its length instead.
        if heard.unicodeScalars.filter(isUnspacedScript).count >= 4 { return true }
        let substance = words.filter { $0.count > 1 && !fillers.contains($0) }
        return substance.count >= 2
    }

    /// Lower-cased letters and digits only, so that formatting doesn't matter.
    private static func essence(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }))
    }

    private static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isIdeographic
            || (0x3040 ... 0x30FF).contains(scalar.value)      // Japanese kana
            || (0xAC00 ... 0xD7AF).contains(scalar.value)      // Korean syllables
    }

    /// How a decline in the model's own words begins (as `essence`).
    private static let declineOpenings = [
        "noanswer", "noreply", "noresponse", "nothingtoanswer",
        "noneedtoanswer", "noneedtoreply", "noneedtorespond",
    ]
    /// A decline in the model's own words is no longer than this.
    private static let longestDecline = 90

    /// Words that make even a two-word sentence a request ("Explain that.").
    private static let askWords: Set<String> = [
        "why", "how", "what", "when", "where", "which", "who", "whose",
        "explain", "elaborate", "describe", "define", "compare", "clarify", "summarize", "summarise",
        "tell", "show", "walk", "continue", "implement", "write", "solve", "design", "give", "list",
        // Indonesian
        "apa", "apakah", "kenapa", "mengapa", "bagaimana", "gimana", "kapan", "siapa", "jelaskan",
        "ceritakan", "sebutkan", "bisakah",
    ]

    /// Words that acknowledge, greet or stall rather than ask for anything.
    private static let fillers: Set<String> = [
        "ok", "okay", "kay", "right", "alright", "all", "yeah", "yes", "yep", "yup", "no", "nope",
        "sure", "great", "good", "nice", "cool", "perfect", "awesome", "fine", "wow", "exactly",
        "interesting", "correct", "true", "indeed", "absolutely", "definitely", "of", "course",
        "thanks", "thank", "you", "so", "very", "much", "well", "hmm", "hm", "mm", "mhm", "uh",
        "huh", "um", "oh", "ah", "got", "it", "its", "see", "sounds", "makes", "sense", "go",
        "ahead", "please", "hello", "hi", "hey", "bye", "that", "thats", "is", "the", "and", "but",
        // Indonesian
        "oke", "ya", "iya", "baik", "sip", "terima", "kasih", "makasih", "betul", "benar",
    ]
}

/// Decides when an automatic answer should be asked for: it is told what the
/// other side says and when they stop talking, and answers "ask now?".
public struct AutoAnswerTrigger: Sendable {
    /// What the other side has said that no answer has been asked for yet.
    public private(set) var unanswered = ""

    public init() {}

    /// The other side finished a phrase.
    public mutating func heard(_ text: String) {
        let joined = unanswered.isEmpty ? text : unanswered + " " + text
        // Only recent speech matters; this also bounds a long session with auto-answer off.
        unanswered = String(joined.suffix(600))
    }

    /// The other side stopped talking. Returns true if an answer should be
    /// asked for now — that is, if they said anything worth answering since
    /// the last time one was.
    public mutating func turnEnded() -> Bool {
        guard AutoAnswer.isWorthAnswering(unanswered) else { return false }
        unanswered = ""
        return true
    }

    /// Everything said so far has been dealt with — an answer to the
    /// conversation was asked for by hand, or the session is over.
    public mutating func markAnswered() {
        unanswered = ""
    }
}

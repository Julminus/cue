import Foundation

/// Who said something during Listen.
public enum Speaker: String, Sendable, Equatable, CaseIterable {
    /// Heard through the computer's audio output — the other side of the call.
    case them
    /// The user's own microphone.
    case me

    public var label: String {
        switch self {
        case .them: return "Them"
        case .me: return "Me"
        }
    }
}

/// One uninterrupted stretch of speech by one speaker.
public struct TranscriptTurn: Equatable, Sendable, Identifiable {
    public let id: Int
    public let speaker: Speaker
    public var text: String

    public init(id: Int, speaker: Speaker, text: String) {
        self.id = id
        self.speaker = speaker
        self.text = text
    }
}

/// The conversation heard so far, together with the answers Cue has given
/// along the way. This is what the model is given as context when asked to
/// answer. The earlier answers are there so that it knows what has already
/// been dealt with, and what "that approach" in a follow-up refers to.
///
/// Answers take a while to arrive, and the conversation doesn't wait for
/// them. So an answer is filed at the point where it was ASKED FOR — a `mark`
/// taken at that moment — not wherever the conversation has got to by the
/// time it is complete.
public final class ConversationTranscript {
    private struct Utterance {
        let id: Int
        let speaker: Speaker
        let text: String
    }

    private var utterances: [Utterance] = []
    /// Answers given, each after the first `position` utterances; in order.
    private var answers: [(position: Int, text: String)] = []
    private var nextID = 0

    /// How an answer is labelled in `formatted`.
    public static let answerLabel = "Cue"
    /// The line that `formatted` puts before the part still to be answered.
    public static let unansweredMarker = "--- new since the last answer ---"
    /// Answers are context, not content: only this much of each is kept.
    static let answerLimit = 600

    public init() {}

    public var isEmpty: Bool { utterances.isEmpty }

    /// Where the conversation stands right now. Keep it to refer to this
    /// point later: "the answer asked for here", "what was said since".
    public var mark: Int { utterances.count }

    /// Add a finished utterance.
    public func append(_ text: String, speaker: Speaker) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        utterances.append(Utterance(id: nextID, speaker: speaker, text: trimmed))
        nextID += 1
    }

    /// Record an answer.
    /// - Parameter mark: Where the conversation stood when the answer was
    ///   asked for (default: now). What was said after that point comes after
    ///   the answer, as a new turn — even if the speaker simply carried on.
    public func appendAnswer(_ text: String, at mark: Int? = nil) {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let position = min(max(mark ?? utterances.count, 0), utterances.count)
        // An answer given before anything was said isn't part of the conversation.
        guard !flat.isEmpty, position > 0 else { return }
        let kept = flat.count > Self.answerLimit ? String(flat.prefix(Self.answerLimit)) + " …" : flat
        // After any answer already filed at that point or before it.
        let index = answers.firstIndex { $0.position > position } ?? answers.count
        answers.insert((position, kept), at: index)
    }

    public func clear() {
        utterances.removeAll()
        answers.removeAll()
    }

    /// The conversation as turns: back-to-back utterances by one speaker are
    /// one turn, unless an answer was given in between.
    public var turns: [TranscriptTurn] {
        var turns: [TranscriptTurn] = []
        let breaks = Set(answers.map(\.position))
        for (index, utterance) in utterances.enumerated() {
            if !breaks.contains(index), let last = turns.indices.last, turns[last].speaker == utterance.speaker {
                turns[last].text += " " + utterance.text
            } else {
                turns.append(TranscriptTurn(id: utterance.id, speaker: utterance.speaker, text: utterance.text))
            }
        }
        return turns
    }

    /// The most recent turn by `speaker`, if they have said anything.
    public func latestTurn(by speaker: Speaker) -> TranscriptTurn? {
        turns.last { $0.speaker == speaker }
    }

    /// The transcript as "Them: …" / "Me: …" lines, with Cue's answers
    /// ("Cue: …") where they were asked for, oldest first, limited to the most
    /// recent `maxChars`. Whole lines are dropped from the start to fit; if
    /// even the latest one is too long, its beginning is cut at a word boundary.
    ///
    /// - Parameter unansweredFrom: A `mark`. If given, `unansweredMarker` is
    ///   put on a line of its own before what was said from that point on, so
    ///   that the model can be told to answer only that part.
    public func formatted(maxChars: Int = 4000, unansweredFrom: Int? = nil) -> String {
        // One entry per line: a turn, an answer, or the marker (which has no label).
        var entries: [(label: String?, text: String)] = []
        var line: (speaker: Speaker, text: String)?
        func endLine() {
            if let current = line { entries.append((current.speaker.label, current.text)) }
            line = nil
        }
        var nextAnswer = 0
        for index in 0 ... utterances.count {
            while nextAnswer < answers.count, answers[nextAnswer].position <= index {
                endLine()
                entries.append((Self.answerLabel, answers[nextAnswer].text))
                nextAnswer += 1
            }
            guard index < utterances.count else { break }
            if let unansweredFrom, index == max(unansweredFrom, 0) {
                endLine()
                entries.append((nil, Self.unansweredMarker))
            }
            let utterance = utterances[index]
            if line?.speaker == utterance.speaker {
                line?.text += " " + utterance.text
            } else {
                endLine()
                line = (utterance.speaker, utterance.text)
            }
        }
        endLine()

        var lines: [String] = []
        var used = 0
        for entry in entries.reversed() {
            let text = entry.label.map { "\($0): \(entry.text)" } ?? entry.text
            let cost = text.count + (lines.isEmpty ? 0 : 1)   // +1 for the newline
            if used + cost <= maxChars {
                lines.append(text)
                used += cost
                continue
            }
            if lines.isEmpty, let label = entry.label {
                // The newest line alone is over budget: keep its tail.
                let prefix = "\(label): …"
                let room = max(0, maxChars - prefix.count)
                var tail = Substring(entry.text.suffix(room))
                if tail.count < entry.text.count, let space = tail.firstIndex(of: " ") {
                    tail = tail[tail.index(after: space)...]
                }
                lines.append(prefix + tail)
            }
            break
        }
        lines.reverse()
        // The part still to be answered started further back than fits: then
        // everything that is left belongs to it.
        if let unansweredFrom, unansweredFrom < utterances.count, !lines.isEmpty,
           !lines.contains(Self.unansweredMarker) {
            lines.insert(Self.unansweredMarker, at: 0)
        }
        return lines.joined(separator: "\n")
    }
}

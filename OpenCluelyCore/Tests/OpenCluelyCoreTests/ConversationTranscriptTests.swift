import Testing
import Foundation
@testable import OpenCluelyCore

struct ConversationTranscriptTests {

    @Test func labelsEachSpeaker() {
        let t = ConversationTranscript()
        t.append("What is a hash map?", speaker: .them)
        t.append("It maps keys to values.", speaker: .me)
        #expect(t.formatted() == "Them: What is a hash map?\nMe: It maps keys to values.")
    }

    @Test func joinsBackToBackUtterancesBySameSpeaker() {
        let t = ConversationTranscript()
        t.append("Let's start simple.", speaker: .them)
        t.append("What is a hash map?", speaker: .them)
        t.append("Sure.", speaker: .me)
        #expect(t.turns.count == 2)
        #expect(t.turns[0].text == "Let's start simple. What is a hash map?")
    }

    @Test func ignoresBlankText() {
        let t = ConversationTranscript()
        t.append("   ", speaker: .them)
        #expect(t.isEmpty)
        #expect(t.formatted() == "")
    }

    @Test func keepsTheMostRecentTurnsWhenOverBudget() {
        let t = ConversationTranscript()
        t.append("first question that is fairly long", speaker: .them)
        t.append("first answer", speaker: .me)
        t.append("second question", speaker: .them)
        let text = t.formatted(maxChars: 40)
        #expect(text == "Me: first answer\nThem: second question")
        #expect(text.count <= 40)
    }

    @Test func trimsAnOverlongLatestTurnAtAWordBoundary() {
        let t = ConversationTranscript()
        t.append("alpha bravo charlie delta echo foxtrot golf hotel", speaker: .them)
        let text = t.formatted(maxChars: 30)
        #expect(text.hasPrefix("Them: …"))
        #expect(text.hasSuffix("golf hotel"))
        #expect(text.count <= 30)
        // No word is cut in half.
        let words = Set("alpha bravo charlie delta echo foxtrot golf hotel".split(separator: " ").map(String.init))
        for word in text.dropFirst("Them: …".count).split(separator: " ") {
            #expect(words.contains(String(word)))
        }
    }

    @Test func clearEmptiesTheTranscript() {
        let t = ConversationTranscript()
        t.append("hello", speaker: .me)
        t.clear()
        #expect(t.isEmpty)
    }

    @Test func turnIDsStayUniqueAfterClearing() {
        let t = ConversationTranscript()
        t.append("one", speaker: .me)
        let first = t.turns[0].id
        t.clear()
        t.append("two", speaker: .me)
        #expect(t.turns[0].id != first)
    }

    /// Back-to-back phrases are one turn, so "their latest turn" is everything
    /// they have said since the user last spoke.
    @Test func findsTheLatestTurnOfEachSpeaker() {
        let t = ConversationTranscript()
        #expect(t.latestTurn(by: .them) == nil)
        t.append("What is a hash map?", speaker: .them)
        let first = t.latestTurn(by: .them)
        t.append("And how does it handle collisions?", speaker: .them)
        #expect(t.latestTurn(by: .them)?.id == first?.id)
        #expect(t.latestTurn(by: .them)?.text == "What is a hash map? And how does it handle collisions?")
        t.append("Let me think.", speaker: .me)
        t.append("Take your time.", speaker: .them)
        #expect(t.latestTurn(by: .them)?.id != first?.id)
        #expect(t.latestTurn(by: .me)?.text == "Let me think.")
    }

    // MARK: - Answers already given

    /// A follow-up such as "and what is the time complexity of that?" only
    /// makes sense — and only gets a fresh answer rather than a repeat of the
    /// last one — if the model can see what it answered before.
    @Test func answersGivenAppearWhereTheyWereGiven() {
        let t = ConversationTranscript()
        t.append("What is a hash map?", speaker: .them)
        t.appendAnswer("A hash map stores key–value pairs.")
        t.append("And what is the time complexity of that?", speaker: .them)
        #expect(t.formatted() == """
            Them: What is a hash map?
            Cue: A hash map stores key–value pairs.
            Them: And what is the time complexity of that?
            """)
    }

    /// What they say after an answer is a new turn, not more of the one that
    /// was answered — so "their latest turn" is only what is still unanswered.
    @Test func speechAfterAnAnswerStartsANewTurn() {
        let t = ConversationTranscript()
        t.append("What is a hash map?", speaker: .them)
        let answered = t.latestTurn(by: .them)
        t.appendAnswer("A hash map stores key–value pairs.")
        t.append("Okay.", speaker: .them)
        t.append("And its time complexity?", speaker: .them)
        #expect(t.turns.count == 2)
        #expect(t.latestTurn(by: .them)?.text == "Okay. And its time complexity?")
        #expect(t.latestTurn(by: .them)?.id != answered?.id)
    }

    @Test func anAnswerIsFlattenedAndShortened() {
        let t = ConversationTranscript()
        t.append("Reverse a linked list.", speaker: .them)
        t.appendAnswer("Use three pointers:\n\n```python\nprev = None\n```\n" + String(repeating: "word ", count: 400))
        let lines = t.formatted().split(separator: "\n").map(String.init)
        #expect(lines.count == 2)                                   // one line per turn or answer
        #expect(lines[1].hasPrefix("Cue: Use three pointers: ```python prev = None ``` word"))
        #expect(lines[1].hasSuffix(" …"))
        #expect(lines[1].count <= ConversationTranscript.answerLimit + 10)
    }

    @Test func anAnswerBeforeAnythingWasSaidIsNotPartOfTheConversation() {
        let t = ConversationTranscript()
        t.appendAnswer("A hash map stores key–value pairs.")
        t.append("Hello.", speaker: .them)
        t.appendAnswer("   ")
        t.append("Can you hear me?", speaker: .them)
        #expect(t.formatted() == "Them: Hello. Can you hear me?")
    }

    @Test func oldAnswersAreDroppedWithOldTurnsWhenOverBudget() {
        let t = ConversationTranscript()
        t.append("first question that is fairly long", speaker: .them)
        t.appendAnswer("first answer that is also fairly long")
        t.append("second question", speaker: .them)
        t.appendAnswer("second answer")
        #expect(t.formatted(maxChars: 45) == "Them: second question\nCue: second answer")
    }

    /// An answer takes seconds to arrive, and they don't stop talking for it.
    /// It belongs where it was asked for — not in the middle of whatever they
    /// have gone on to say by the time it is complete.
    @Test func anAnswerIsFiledWhereItWasAskedFor() {
        let t = ConversationTranscript()
        t.append("What is a hash map?", speaker: .them)
        let asked = t.mark
        t.append("And while you think about that,", speaker: .them)       // said while the answer was being written
        t.append("how would you handle collisions?", speaker: .them)
        t.appendAnswer("A hash map stores key–value pairs.", at: asked)
        #expect(t.formatted() == """
            Them: What is a hash map?
            Cue: A hash map stores key–value pairs.
            Them: And while you think about that, how would you handle collisions?
            """)
        // What they said after the question is a turn of its own, whole.
        #expect(t.latestTurn(by: .them)?.text == "And while you think about that, how would you handle collisions?")
    }

    @Test func answersAskedForAtTheSamePointKeepTheirOrder() {
        let t = ConversationTranscript()
        t.append("First question.", speaker: .them)
        let first = t.mark
        t.append("Second question.", speaker: .them)
        let second = t.mark
        t.appendAnswer("second answer", at: second)                        // arrives first
        t.appendAnswer("first answer", at: first)
        t.appendAnswer("an afterthought", at: first)
        #expect(t.formatted() == """
            Them: First question.
            Cue: first answer
            Cue: an afterthought
            Them: Second question.
            Cue: second answer
            """)
    }

    // MARK: - What is still to be answered

    /// A request is about what is new. The transcript shows where that begins.
    @Test func marksWhereTheUnansweredPartBegins() {
        let t = ConversationTranscript()
        t.append("How would you design a rate limiter?", speaker: .them)
        let answeredUpTo = t.mark
        t.append("Sure, let me think.", speaker: .me)
        t.append("Take your time.", speaker: .them)
        #expect(t.formatted(unansweredFrom: answeredUpTo) == """
            Them: How would you design a rate limiter?
            \(ConversationTranscript.unansweredMarker)
            Me: Sure, let me think.
            Them: Take your time.
            """)
        // Without a mark there is no marker.
        #expect(!t.formatted().contains(ConversationTranscript.unansweredMarker))
    }

    /// The new part can begin in the middle of someone's turn: they simply
    /// carried on talking after the last answer was asked for.
    @Test func theMarkerCanFallInTheMiddleOfATurn() {
        let t = ConversationTranscript()
        t.append("Can you explain what a hash map is", speaker: .them)
        let asked = t.mark
        t.append("and how it handles collisions?", speaker: .them)
        #expect(t.formatted(unansweredFrom: asked) == """
            Them: Can you explain what a hash map is
            \(ConversationTranscript.unansweredMarker)
            Them: and how it handles collisions?
            """)
        #expect(t.turns.count == 1)                                        // marking doesn't change the conversation
    }

    @Test func everythingIsNewWhenNothingHasBeenAnswered() {
        let t = ConversationTranscript()
        t.append("Tell me about yourself.", speaker: .them)
        #expect(t.formatted(unansweredFrom: 0) == "\(ConversationTranscript.unansweredMarker)\nThem: Tell me about yourself.")
        // And nothing is marked when nothing is new.
        #expect(t.formatted(unansweredFrom: t.mark) == "Them: Tell me about yourself.")
    }

    /// If the new part is longer than fits, what is kept is all new — and
    /// still says so.
    @Test func theMarkerSurvivesWhenTheNewPartIsCutToFit() {
        let t = ConversationTranscript()
        t.append("old question", speaker: .them)
        let answeredUpTo = t.mark
        t.append("a long explanation of the system they want built", speaker: .them)
        t.append("okay", speaker: .me)
        t.append("so how would you start?", speaker: .them)
        let text = t.formatted(maxChars: 45, unansweredFrom: answeredUpTo)
        #expect(text == "\(ConversationTranscript.unansweredMarker)\nMe: okay\nThem: so how would you start?")
    }

    @Test func clearingForgetsTheAnswersToo() {
        let t = ConversationTranscript()
        t.append("What is a hash map?", speaker: .them)
        t.appendAnswer("A hash map stores key–value pairs.")
        t.clear()
        t.append("New session.", speaker: .them)
        t.append("Still the same turn.", speaker: .them)
        #expect(t.formatted() == "Them: New session. Still the same turn.")
    }
}

struct TranscriptCleanerTests {

    @Test func removesNonSpeechAnnotations() {
        #expect(TranscriptCleaner.clean("[MUSIC] Hello there (laughs) friend *sigh*") == "Hello there friend")
        #expect(TranscriptCleaner.clean(" [BLANK_AUDIO] ") == "")
        #expect(TranscriptCleaner.clean("(keyboard clicking)") == "")
        #expect(TranscriptCleaner.clean("♪♪") == "")
    }

    @Test func keepsSentencePunctuation() {
        #expect(TranscriptCleaner.clean(" Can you reverse a linked list? ") == "Can you reverse a linked list?")
        #expect(TranscriptCleaner.clean("Okay.") == "Okay.")
    }

    @Test func dropsLeftoverPunctuationFromRemovedTags() {
        #expect(TranscriptCleaner.clean("[BLANK_AUDIO] - So, where were we?") == "So, where were we?")
        #expect(TranscriptCleaner.clean("...") == "")
    }

    @Test func dropsPhrasesInventedFromSilence() {
        #expect(TranscriptCleaner.clean("Thanks for watching!") == "")
        #expect(TranscriptCleaner.clean(" you") == "")
        #expect(TranscriptCleaner.clean("Thank you for watching, and I'll see you next time.") == "")
        // …but not real speech that merely contains those words.
        #expect(TranscriptCleaner.clean("Thank you, that makes sense.") == "Thank you, that makes sense.")
        #expect(TranscriptCleaner.clean("Can you hear me?") == "Can you hear me?")
    }
}

struct EchoDetectorTests {

    @Test func sameWordsThroughTheSpeakersAreAnEcho() {
        let system = "Can you explain the difference between a process and a thread?"
        // The microphone's copy is rarely word-perfect.
        #expect(EchoDetector.isEcho(microphone: "can you explain the difference between a process and thread", system: system))
        #expect(EchoDetector.isEcho(microphone: "the difference between a process and a threat", system: system))
    }

    @Test func differentWordsAreTheUsersOwnSpeech() {
        let system = "Can you explain the difference between a process and a thread?"
        #expect(!EchoDetector.isEcho(microphone: "Sure, give me a second to think about that.", system: system))
        #expect(!EchoDetector.isEcho(microphone: "Yes.", system: system))
    }

    @Test func nothingPlayingMeansNoEcho() {
        #expect(!EchoDetector.isEcho(microphone: "What is a hash map?", system: ""))
        #expect(EchoDetector.overlap(microphone: "", system: "anything") == 0)
    }

    @Test func repeatedWordsMustBeMatchedOneForOne() {
        // "no" appears once in the system audio, so only one of these can match.
        #expect(EchoDetector.overlap(microphone: "no no no no", system: "no problem") == 0.25)
    }
}

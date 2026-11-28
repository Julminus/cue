import Testing
import Foundation
@testable import OpenCluelyCore

struct AutoAnswerTests {

    // MARK: - Is it worth asking the model at all?

    @Test func questionsAndRequestsAreWorthAnswering() {
        for heard in [
            "Can you explain what a hash map is, and how it handles collisions?",
            "Tell me about a time you disagreed with a teammate.",
            "Explain polymorphism.",
            "Reverse a linked list in place.",
            "Why?",
            "Okay, so what is the time complexity of that?",
            "Bisa jelaskan apa itu hash map?",
            // Short, and easy to mistake for filler:
            "Explain that.",
            "Elaborate.",
            "Okay, go ahead and explain.",
            "Why is that",
            "Continue.",
            "Jelaskan.",
            // No spaces between words, and no Western question mark:
            "请介绍一下你自己。",
            "自己紹介をお願いします。",
        ] {
            #expect(AutoAnswer.isWorthAnswering(heard), "\(heard)")
        }
    }

    /// While the user is answering, the other person keeps saying things like
    /// these. None of them should cost a request.
    @Test func acknowledgementsAndFillersAreNot() {
        for heard in [
            "Okay.", "Mm-hmm.", "Right, right. Okay.", "Got it, thanks.", "Thank you so much.",
            "Yeah, that makes sense.", "Sounds good.", "Go ahead.", "I see.", "Oke, terima kasih.",
            "Um, so…", "好的。", "", "   ",
        ] {
            #expect(!AutoAnswer.isWorthAnswering(heard), "\(heard)")
        }
    }

    // MARK: - Did the model find anything to answer?

    /// The token it was asked for settles it the moment it has arrived,
    /// however it is dressed up.
    @Test func theTokenIsRecognisedAtOnce() {
        for reply in [
            "NO_ANSWER", "NO_ANSWER.", "**NO_ANSWER**", "`NO_ANSWER`", "\"NO_ANSWER\"", "  NO_ANSWER\n",
            "NO_ANSWER ✔️", "NO_ANSWER — they are only saying hello.", "Cue: NO_ANSWER", "cue:NO_ANSWER",
        ] {
            #expect(AutoAnswer.verdict(on: reply) == .nothingToAnswer, "\(reply)")
        }
    }

    /// Models don't always copy the token: some say it in their own words.
    /// Such a reply is short, so it is judged once it has ended.
    @Test func aShortReplyInTheModelsOwnWordsIsADeclineOnceItHasEnded() {
        for reply in [
            "No answer needed", "No answer needed.", "no_answer", "No answer is needed.", "No answer required",
            "**No answer needed.**", "No reply needed here.", "No response is needed.", "Nothing to answer.",
            "No need to answer that.", "Cue: No answer needed",
        ] {
            #expect(AutoAnswer.verdict(on: reply) == .undecided, "\(reply)")
            #expect(AutoAnswer.verdict(on: reply, isComplete: true) == .nothingToAnswer, "\(reply)")
            #expect(AutoAnswer.isDecline(reply), "\(reply)")
        }
    }

    /// …but a reply that opens that way and then goes on at length is an answer.
    @Test func aLongReplyThatOpensLikeADeclineIsAnAnswer() {
        let reply = "No answer is strictly right here, but the usual choice is a hash map: it gives constant-time lookups on average."
        #expect(AutoAnswer.verdict(on: reply) == .answer)
        #expect(!AutoAnswer.isDecline(reply))
    }

    @Test func aRealAnswerIsRecognisedFromItsFirstWords() {
        for reply in ["A hash map stores", "Sure", "```python", "No, a hash map is not ordered.", "None of them.",
                      "Nothing in the standard library does that", "42", "Cue: A hash map stores", "Currying is"] {
            #expect(AutoAnswer.verdict(on: reply) == .answer, "\(reply)")
        }
    }

    /// The reply arrives a few characters at a time. Until it can no longer
    /// turn into a decline, nothing of it must be shown.
    @Test func staysUndecidedWhileTheReplyCouldStillGoEitherWay() {
        for reply in ["", " ", "N", "NO", "NO_", "NO_ANS", "No", "No ans", "Nothing", "No need to", "**", "```", "\n", "Cu", "Cue", "Cue:", "Cue: "] {
            #expect(AutoAnswer.verdict(on: reply) == .undecided, "\(reply)")
        }
    }

    @Test func aReplyThatEndsWhileUndecidedIsAnAnswerUnlessItIsEmpty() {
        #expect(AutoAnswer.verdict(on: "No.", isComplete: true) == .answer)
        #expect(AutoAnswer.verdict(on: "…", isComplete: true) == .answer)
        #expect(AutoAnswer.verdict(on: "Nothing.", isComplete: true) == .answer)
        #expect(AutoAnswer.verdict(on: "", isComplete: true) == .undecided)
        #expect(AutoAnswer.verdict(on: " \n", isComplete: true) == .undecided)
    }

    /// Once a streaming reply has been judged, more of it never changes the verdict.
    @Test func theVerdictOnAStreamingReplyIsFinal() {
        for reply in ["NO_ANSWER.", "No, it is not thread-safe by default.", "A hash map maps keys to values.",
                      "Cue: NO_ANSWER", "Cue: It maps keys to values."] {
            var decided: AutoAnswer.Verdict?
            var soFar = ""
            for character in reply {
                soFar.append(character)
                let verdict = AutoAnswer.verdict(on: soFar)
                if let decided { #expect(verdict == decided, "\(soFar)") }
                if verdict != .undecided { decided = verdict }
            }
            #expect(decided != nil, "\(reply)")
        }
    }

    /// A model may explain itself first and only then give the token; a local
    /// reasoning model may leak its deliberation before it. Either way the
    /// reply, once complete, is a decline.
    @Test func aDeclineAfterAPreambleIsStillADecline() {
        #expect(AutoAnswer.isDecline("They are only greeting you, so there is nothing to say.\nNO_ANSWER"))
        #expect(AutoAnswer.isDecline("NO_ANSWER"))
        #expect(!AutoAnswer.isDecline("A hash map stores key–value pairs."))
        #expect(!AutoAnswer.isDecline(""))
    }

    /// The transcript labels earlier answers "Cue:", and some models copy the
    /// label onto their reply. It isn't part of the answer.
    @Test func aCopiedLabelIsNotPartOfTheAnswer() {
        #expect(AutoAnswer.withoutLabel("Cue: A hash map stores key–value pairs.") == "A hash map stores key–value pairs.")
        #expect(AutoAnswer.withoutLabel("  cue:It depends.") == "It depends.")
        #expect(AutoAnswer.withoutLabel("Cue cards help.") == "Cue cards help.")
        #expect(AutoAnswer.withoutLabel("A queue: first in, first out.") == "A queue: first in, first out.")
    }

    @Test func theRequestSaysHowToDeclineAndWhereTheNewPartBegins() {
        #expect(AutoAnswer.request.contains(AutoAnswer.nothingToAnswer))
        #expect(AutoAnswer.request.contains(ConversationTranscript.unansweredMarker))
    }

    // MARK: - When to ask
    //
    // (`#expect` can't call a mutating method, hence the small wrapper.)

    private final class Conversation {
        private var trigger = AutoAnswerTrigger()
        var unanswered: String { trigger.unanswered }
        func theySay(_ text: String) { trigger.heard(text) }
        func theyStop() -> Bool { trigger.turnEnded() }
        func answeredByHand() { trigger.markAnswered() }
    }

    @Test func asksOnceWhenTheyStopAfterAskingSomething() {
        let conversation = Conversation()
        conversation.theySay("Can you explain what a hash map is?")
        #expect(conversation.theyStop())
        #expect(!conversation.theyStop())                  // the same words are not asked about twice
    }

    @Test func nothingSaidMeansNothingToAsk() {
        #expect(!Conversation().theyStop())
    }

    /// An "okay" on its own is let go, but it is still part of what they said
    /// when the question that follows it arrives.
    @Test func anAcknowledgementIsSkippedAndTheNextQuestionStillAsked() {
        let conversation = Conversation()
        conversation.theySay("Okay.")
        #expect(!conversation.theyStop())
        conversation.theySay("So how would you reverse a linked list?")
        #expect(conversation.unanswered == "Okay. So how would you reverse a linked list?")
        #expect(conversation.theyStop())
        #expect(conversation.unanswered.isEmpty)
    }

    /// ⌘↩ answered the conversation by hand: what was said up to then is done.
    @Test func answeringByHandClearsWhatWasWaiting() {
        let conversation = Conversation()
        conversation.theySay("What is a heap?")
        conversation.answeredByHand()
        #expect(!conversation.theyStop())
    }

    @Test func remembersOnlyRecentSpeech() {
        let conversation = Conversation()
        for _ in 0 ..< 200 { conversation.theySay("They talk and talk about the roadmap.") }
        #expect(conversation.unanswered.count <= 600)
        #expect(conversation.theyStop())
    }
}

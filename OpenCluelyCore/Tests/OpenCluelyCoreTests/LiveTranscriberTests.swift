import Testing
import Foundation
@testable import OpenCluelyCore

// A stand-in speech recogniser: each test "phrase" is a tone of a particular
// loudness, and the recogniser maps the loudness it hears back to the words.
private let question = "Can you explain the difference between a process and a thread?"
private let followUp = "How would you reverse a linked list?"
private let reply = "Sure, give me a moment to think."

private let phrases: [(amplitude: Float, text: String)] = [
    (0.2, question), (0.3, followUp), (0.4, reply),
]

private func say(_ text: String, seconds: Double = 2.0) -> [Float] {
    TestAudio.tone(seconds, amplitude: phrases.first { $0.text == text }!.amplitude)
}

private let recognizer: LiveTranscriber.Recognizer = { samples, _ in
    let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
    guard peak > 0.05 else { return "" }
    return phrases.min { abs($0.amplitude - peak) < abs($1.amplitude - peak) }!.text
}

/// Feed both sources in step, 100 ms at a time, the way live capture delivers
/// them, then stop and return everything the transcriber reported.
private func transcribe(system: [Float] = [], microphone: [Float] = [],
                        recognize: @escaping LiveTranscriber.Recognizer = recognizer) async -> [LiveTranscriber.Event] {
    let transcriber = LiveTranscriber(recognize: recognize)
    let collector = Task {
        var events: [LiveTranscriber.Event] = []
        for await event in transcriber.events { events.append(event) }
        return events
    }
    let chunk = 1600
    var index = 0
    while index < max(system.count, microphone.count) {
        let time = Double(index + chunk) / 16_000
        if index < system.count {
            await transcriber.append(Array(system[index ..< min(index + chunk, system.count)]), speaker: .them, at: time)
        }
        if index < microphone.count {
            await transcriber.append(Array(microphone[index ..< min(index + chunk, microphone.count)]), speaker: .me, at: time)
        }
        index += chunk
        await Task.yield()
    }
    await transcriber.finish()
    return await collector.value
}

private func finals(_ events: [LiveTranscriber.Event]) -> [LiveTranscriber.Event] {
    events.filter { if case .final = $0 { return true } else { return false } }
}

/// Everything except live previews: finished phrases and the ends of turns.
private func milestones(_ events: [LiveTranscriber.Event]) -> [LiveTranscriber.Event] {
    events.filter { if case .partial = $0 { return false } else { return true } }
}

/// A conversation fed in stages, for tests about the ORDER in which things are
/// reported. `finish()` returns every milestone of the session, in order.
private final class LiveSession {
    let transcriber: LiveTranscriber
    private let collector: Task<[LiveTranscriber.Event], Never>
    private var fed = 0          // samples fed so far (both sources advance together)

    init(config: SpeechSegmenter.Config = .init(), recognize: @escaping LiveTranscriber.Recognizer = recognizer) {
        let transcriber = LiveTranscriber(config: config, recognize: recognize)
        self.transcriber = transcriber
        self.collector = Task {
            var events: [LiveTranscriber.Event] = []
            for await event in transcriber.events { events.append(event) }
            return events
        }
    }

    /// Feed the next stretch of audio, 100 ms at a time. A source left out is
    /// delivering silence.
    func feed(system: [Float] = [], microphone: [Float] = []) async {
        let length = max(system.count, microphone.count)
        func slice(_ source: [Float], _ range: Range<Int>) -> [Float] {
            range.map { $0 < source.count ? source[$0] : 0 }
        }
        var index = 0
        while index < length {
            let range = index ..< min(index + 1600, length)
            fed += range.count
            let time = Double(fed) / 16_000
            await transcriber.append(slice(system, range), speaker: .them, at: time)
            await transcriber.append(slice(microphone, range), speaker: .me, at: time)
            index = range.upperBound
        }
    }

    /// Let recognition catch up with everything fed so far.
    func settle() async {
        await transcriber.settled()
    }

    /// Stop listening (once recognition has caught up) and return every
    /// finished phrase and end of turn that was reported.
    func finish() async -> [LiveTranscriber.Event] {
        await transcriber.settled()
        await transcriber.finish()
        return milestones(await collector.value)
    }
}

/// Lets a test hold one recognition call open until it chooses to let it finish.
private actor Gate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        enterWaiters.forEach { $0.resume() }
        enterWaiters.removeAll()
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { enterWaiters.append($0) } }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

struct LiveTranscriberTests {

    @Test func eachUtteranceIsCommittedOnceInOrder() async {
        let system = TestAudio.silence(0.5) + say(question) + TestAudio.silence(1.2)
                   + say(followUp, seconds: 1.5) + TestAudio.silence(1.2)
        let events = await transcribe(system: system)
        #expect(finals(events) == [.final(.them, question), .final(.them, followUp)])
    }

    /// The reported bug: speaking into the microphone produced nothing at all.
    @Test func speechIntoTheMicrophoneIsTranscribed() async {
        let microphone = TestAudio.silence(0.5) + say(question) + TestAudio.silence(1.2)
        let events = await transcribe(microphone: microphone)
        #expect(finals(events) == [.final(.me, question)])
    }

    @Test func bothSidesOfAConversationAreLabelled() async {
        let system = TestAudio.silence(0.5) + say(question) + TestAudio.silence(6)
        let microphone = TestAudio.silence(4.5) + say(reply) + TestAudio.silence(2)
        let events = await transcribe(system: system, microphone: microphone)
        #expect(finals(events) == [.final(.them, question), .final(.me, reply)])
    }

    /// Without headphones the microphone hears the speakers. That copy of the
    /// other person's words must not show up again as something "Me" said.
    @Test func microphonePickingUpTheSpeakersIsNotTranscribedTwice() async {
        let system = TestAudio.silence(0.5) + say(question) + TestAudio.silence(2.5)
        let microphone = TestAudio.silence(0.6) + say(question) + TestAudio.silence(2.4)   // same words, a beat later
        let events = await transcribe(system: system, microphone: microphone)
        #expect(finals(events) == [.final(.them, question)])
        // …and it must not flicker past in the live preview either.
        for event in events {
            if case .partial(.me, let text) = event { #expect(text.isEmpty) }
        }
    }

    /// Recognition takes time, and the conversation doesn't wait. Here a
    /// microphone preview is still being recognised when the other person's
    /// sentence ends; when it comes back, that sentence's final text hasn't been
    /// committed yet. The preview must still be recognised as an echo.
    @Test func echoPreviewIsHiddenEvenWhileTheOtherSidesTextIsStillPending() async {
        let gate = Gate()
        let echoLevel: Float = 0.25   // maps to the same words as the system audio
        let slowMicPreview: LiveTranscriber.Recognizer = { samples, isFinal in
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            if !isFinal, abs(peak - echoLevel) < 0.02 { await gate.enterAndWait() }
            return peak > 0.05 ? question : ""
        }
        let transcriber = LiveTranscriber(recognize: slowMicPreview)
        let collector = Task {
            var events: [LiveTranscriber.Event] = []
            for await event in transcriber.events { events.append(event) }
            return events
        }
        let system = TestAudio.silence(0.5) + say(question) + TestAudio.silence(4)
        let microphone = TestAudio.silence(0.6) + TestAudio.tone(3.4, amplitude: echoLevel) + TestAudio.silence(2.5)

        func feed(from: Double, to: Double) async {
            var index = Int(from * 16_000)
            while index < Int(to * 16_000) {
                let time = Double(index + 1600) / 16_000
                await transcriber.append(Array(system[index ..< index + 1600]), speaker: .them, at: time)
                await transcriber.append(Array(microphone[index ..< index + 1600]), speaker: .me, at: time)
                index += 1600
            }
        }

        await feed(from: 0, to: 2.0)
        await gate.waitUntilEntered()        // a microphone preview is now being recognised…
        await feed(from: 2.0, to: 3.5)       // …while the other person's sentence ends (text not committed yet)
        await gate.release()
        await feed(from: 3.5, to: 6.5)
        await transcriber.finish()

        let events = await collector.value
        #expect(finals(events) == [.final(.them, question)])
        for event in events {
            if case .partial(.me, let text) = event { #expect(text.isEmpty) }
        }
    }

    @Test func talkingOverTheOtherPersonIsKept() async {
        let system = TestAudio.silence(0.5) + say(question, seconds: 3) + TestAudio.silence(2.5)
        let microphone = TestAudio.silence(1.0) + say(reply, seconds: 1.5) + TestAudio.silence(3.5)
        let events = await transcribe(system: system, microphone: microphone)
        #expect(Set(finals(events).map(String.init(describing:)))
                == Set([LiveTranscriber.Event.final(.them, question), .final(.me, reply)].map(String.init(describing:))))
    }

    /// Echo detection is about what overlapped in time. Reading the question
    /// back several seconds later is the user speaking, not an echo.
    @Test func repeatingTheQuestionLaterIsNotAnEcho() async {
        let system = TestAudio.silence(0.5) + say(question) + TestAudio.silence(8)
        let microphone = TestAudio.silence(6) + say(question) + TestAudio.silence(2.5)
        let events = await transcribe(system: system, microphone: microphone)
        #expect(finals(events) == [.final(.them, question), .final(.me, question)])
    }

    @Test func stoppingMidSentenceStillDeliversIt() async {
        let events = await transcribe(microphone: TestAudio.silence(0.3) + say(question, seconds: 1.2))
        #expect(finals(events) == [.final(.me, question)])
    }

    @Test func aLivePreviewIsShownThenReplacedByTheFinalText() async throws {
        let events = await transcribe(system: TestAudio.silence(0.3) + say(question, seconds: 4) + TestAudio.silence(1.2))
        let finalIndex = try #require(events.firstIndex(of: .final(.them, question)))
        let previewIndex = try #require(events.firstIndex(of: .partial(.them, question)))
        #expect(previewIndex < finalIndex)
        // The preview is cleared before the final text is committed, so the
        // sentence is never on screen twice.
        #expect(events[finalIndex - 1] == .partial(.them, ""))
    }

    /// A source can stop delivering audio altogether — capture interrupted, or
    /// simply nothing playing. The phrase being spoken at that moment must still
    /// reach the transcript, without waiting for Listen to be switched off.
    @Test func aPhraseIsCommittedWhenItsSourceGoesQuiet() async {
        let transcriber = LiveTranscriber(recognize: recognizer)
        let audio = TestAudio.silence(0.3) + say(question, seconds: 1.5)     // …and then nothing at all
        var time = 0.0
        for start in stride(from: 0, to: audio.count, by: 1600) {
            time = Double(start + 1600) / 16_000
            await transcriber.append(Array(audio[start ..< min(start + 1600, audio.count)]), speaker: .them, at: time)
        }
        await transcriber.tick(at: time + 0.2)
        await transcriber.tick(at: time + 0.7)     // a short gap is not the end of a phrase
        await transcriber.tick(at: time + 1.4)     // this long without any audio arriving is

        // If nothing arrives, give up rather than hang (cancel emits nothing).
        let watchdog = Task { try? await Task.sleep(nanoseconds: 3_000_000_000); await transcriber.cancel() }
        var committed: [LiveTranscriber.Event] = []
        for await event in transcriber.events {
            if case .final = event { committed.append(event); break }
        }
        watchdog.cancel()
        #expect(committed == [.final(.them, question)])
    }

    /// If the meeting audio stops in mid-sentence, what the user then says must
    /// not be held back waiting for a comparison that can never be made.
    @Test func microphoneIsNotHeldBackWhenMeetingAudioStops() async {
        let transcriber = LiveTranscriber(recognize: recognizer)
        let system = TestAudio.silence(0.3) + say(question, seconds: 1.7)                      // stops dead at 2.0 s
        let microphone = TestAudio.silence(2.5) + say(reply, seconds: 1.5) + TestAudio.silence(2.5)
        for start in stride(from: 0, to: microphone.count, by: 1600) {
            let time = Double(start + 1600) / 16_000
            if start < system.count {
                await transcriber.append(Array(system[start ..< min(start + 1600, system.count)]), speaker: .them, at: time)
            }
            await transcriber.append(Array(microphone[start ..< start + 1600]), speaker: .me, at: time)
            await transcriber.tick(at: time)
        }

        let watchdog = Task { try? await Task.sleep(nanoseconds: 3_000_000_000); await transcriber.cancel() }
        var committed: [LiveTranscriber.Event] = []
        for await event in transcriber.events {
            if case .final = event { committed.append(event) }
            if committed.count == 2 { break }
        }
        watchdog.cancel()
        #expect(committed == [.final(.them, question), .final(.me, reply)])
    }

    /// Audio can arrive late: its timestamps then trail the clock by more than
    /// the quiet timeout even though it is still flowing. That lag must not be
    /// taken for silence, or a sentence would be cut up while it is being spoken.
    @Test func lateArrivingAudioIsNotMistakenForSilence() async {
        let transcriber = LiveTranscriber(recognize: recognizer)
        let audio = TestAudio.silence(0.3) + say(question, seconds: 4) + TestAudio.silence(1.2)
        for start in stride(from: 0, to: audio.count, by: 1600) {
            let captured = Double(start + 1600) / 16_000
            await transcriber.append(Array(audio[start ..< min(start + 1600, audio.count)]), speaker: .them, at: captured)
            await transcriber.tick(at: captured + 3)      // the clock runs 3 s ahead of the audio's timestamps
        }
        await transcriber.finish()
        var committed: [LiveTranscriber.Event] = []
        for await event in transcriber.events { if case .final = event { committed.append(event) } }
        #expect(committed == [.final(.them, question)])   // one whole phrase, not fragments
    }

    @Test func cancelAbandonsWhatHasNotBeenRecognised() async {
        let transcriber = LiveTranscriber(recognize: recognizer)
        let audio = TestAudio.silence(0.3) + say(question, seconds: 1.0)     // an unfinished phrase
        for start in stride(from: 0, to: audio.count, by: 1600) {
            await transcriber.append(Array(audio[start ..< min(start + 1600, audio.count)]), speaker: .me,
                                     at: Double(start + 1600) / 16_000)
        }
        await transcriber.cancel()
        await transcriber.finish()      // harmless after a cancel
        var finals = 0
        for await event in transcriber.events { if case .final = event { finals += 1 } }
        #expect(finals == 0)
    }

    @Test func noiseThatIsNotSpeechProducesNoText() async {
        // The recogniser returns only a non-speech tag, as whisper does for music.
        let events = await transcribe(system: TestAudio.silence(0.3) + say(question) + TestAudio.silence(1.2),
                                      recognize: { _, _ in "[MUSIC]" })
        #expect(finals(events).isEmpty)
    }

    @Test func silenceProducesNoEvents() async {
        let events = await transcribe(system: TestAudio.silence(3), microphone: TestAudio.silence(3))
        #expect(events.isEmpty)
    }

    @Test func audioAfterFinishIsIgnoredAndTheStreamEnds() async {
        let transcriber = LiveTranscriber(recognize: recognizer)
        await transcriber.finish()
        await transcriber.append(say(question), speaker: .me, at: 1)
        var count = 0
        for await _ in transcriber.events { count += 1 }
        #expect(count == 0)
    }

    // MARK: - Knowing when someone has stopped talking

    /// The moment to answer without being asked: they said something, and
    /// then went quiet.
    @Test func askingSomethingAndGoingQuietEndsTheirTurn() async {
        let session = LiveSession()
        await session.feed(system: TestAudio.silence(0.5) + say(question) + TestAudio.silence(1.5))
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them)])
    }

    @Test func eachTimeTheyStopIsReportedOnce() async {
        let session = LiveSession()
        // Staying quiet for a long while is not another turn.
        await session.feed(system: TestAudio.silence(0.5) + say(question) + TestAudio.silence(7))
        await session.feed(system: say(followUp, seconds: 1.5) + TestAudio.silence(1.5))
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them),
                                           .final(.them, followUp), .turnEnded(.them)])
    }

    /// Recognition takes a moment. If they are talking again by the time
    /// their words have been recognised, they hadn't finished.
    @Test func carryingOnBeforeTheirWordsAreRecognisedIsNotTheEndOfTheTurn() async {
        let gate = Gate()
        let session = LiveSession(recognize: { samples, isFinal in
            if isFinal { await gate.enterAndWait() }       // holds the first phrase; later ones pass
            return await recognizer(samples, isFinal)
        })
        await session.feed(system: TestAudio.silence(0.5) + say(question) + TestAudio.silence(1.0))
        await gate.waitUntilEntered()                      // the question is being recognised…
        await session.feed(system: say(followUp, seconds: 1.5))   // …and they are already saying more
        await gate.release()
        await session.settle()                             // the question is in the transcript, mid-sentence
        await session.feed(system: TestAudio.silence(1.5))
        #expect(await session.finish() == [.final(.them, question), .final(.them, followUp), .turnEnded(.them)])
    }

    /// A long utterance is cut at a mere breath so that it can be transcribed.
    /// That cut is not the speaker stopping.
    @Test func aBreathInALongSpeechIsNotTheEndOfTheTurn() async {
        var config = SpeechSegmenter.Config()
        config.softMaxMs = 3_000
        let session = LiveSession(config: config)
        await session.feed(system: say(question, seconds: 3.5) + TestAudio.silence(0.4))
        await session.settle()                             // cut at the breath, and transcribed
        await session.feed(system: say(followUp, seconds: 1.5) + TestAudio.silence(1.5))
        #expect(await session.finish() == [.final(.them, question), .final(.them, followUp), .turnEnded(.them)])
    }

    /// …but if nothing follows the breath, the turn does end, once they have
    /// been quiet for as long as any other pause.
    @Test func aLongSpeechFollowedByQuietEndsTheTurn() async {
        var config = SpeechSegmenter.Config()
        config.softMaxMs = 3_000
        let session = LiveSession(config: config)
        await session.feed(system: say(question, seconds: 3.5) + TestAudio.silence(0.5))
        await session.settle()
        await session.feed(system: TestAudio.silence(0.4))
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them)])

        // Stopped half a second into that quiet, the turn had not ended yet.
        let early = LiveSession(config: config)
        await early.feed(system: say(question, seconds: 3.5) + TestAudio.silence(0.5))
        #expect(await early.finish() == [.final(.them, question)])
    }

    /// A noise right after their last words opens a phrase that comes to
    /// nothing. The turn it interrupted must still end.
    @Test func aNoiseAfterTheirLastWordsDoesNotSwallowTheEndOfTheTurn() async {
        let gate = Gate()
        let session = LiveSession(recognize: { samples, isFinal in
            if isFinal { await gate.enterAndWait() }
            return await recognizer(samples, isFinal)
        })
        await session.feed(system: TestAudio.silence(0.5) + say(question) + TestAudio.silence(0.8))
        await gate.waitUntilEntered()
        await session.feed(system: TestAudio.tone(0.1))    // a cough, while the question is being recognised
        await gate.release()
        await session.settle()
        await session.feed(system: TestAudio.silence(1.5))
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them)])
    }

    /// A source that simply stops delivering audio after the last word gives
    /// no silence to measure. The clock stands in for it.
    @Test func aSourceThatGoesDeadEndsTheTurnByTheClock() async {
        let audio = TestAudio.silence(0.3) + say(question, seconds: 1.5)     // …then nothing at all
        let time = TestAudio.seconds(audio)

        let session = LiveSession()
        await session.feed(system: audio)
        await session.transcriber.tick(at: time + 0.2)
        await session.transcriber.tick(at: time + 0.7)
        await session.transcriber.tick(at: time + 1.4)
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them)])

        // A short gap in delivery is not the end: here it is Listen being
        // switched off that delivers the phrase.
        let brief = LiveSession()
        await brief.feed(system: audio)
        await brief.transcriber.tick(at: time + 0.2)
        await brief.transcriber.tick(at: time + 0.7)
        #expect(await brief.finish() == [.final(.them, question)])
    }

    /// The same, when the source goes dead only after their words have been
    /// recognised: no more audio will arrive to show that they stayed quiet.
    @Test func aSourceThatGoesDeadAfterTheirWordsWereRecognisedStillEndsTheTurn() async {
        var config = SpeechSegmenter.Config()
        config.softMaxMs = 3_000
        let audio = say(question, seconds: 3.5) + TestAudio.silence(0.4)     // cut at the breath; then nothing
        let time = TestAudio.seconds(audio)

        let session = LiveSession(config: config)
        await session.feed(system: audio)
        await session.settle()
        await session.transcriber.tick(at: time + 0.2)
        await session.transcriber.tick(at: time + 0.8)
        #expect(await session.finish() == [.final(.them, question), .turnEnded(.them)])
    }

    /// If the source goes dead in the middle of a phrase, that phrase is
    /// still on its way into the transcript: the turn ends after it, once.
    @Test func aSourceThatGoesDeadMidPhraseDeliversThePhraseBeforeEndingTheTurn() async {
        var config = SpeechSegmenter.Config()
        config.softMaxMs = 3_000
        // A long first phrase (cut at the breath), then more — and the audio stops mid-word.
        let audio = say(question, seconds: 3.5) + TestAudio.silence(0.3) + say(followUp, seconds: 1.0)
        let time = TestAudio.seconds(audio)

        let session = LiveSession(config: config)
        await session.feed(system: audio)
        await session.settle()
        await session.transcriber.tick(at: time + 0.2)
        await session.transcriber.tick(at: time + 0.95)    // quiet for a while, but the phrase is still open
        await session.transcriber.tick(at: time + 1.4)     // now it is taken to be over
        #expect(await session.finish() == [.final(.them, question), .final(.them, followUp), .turnEnded(.them)])
    }

    /// Switching Listen off in mid-sentence delivers the words, but it isn't
    /// the other person finishing.
    @Test func stoppingListenIsNotTheOtherSideStopping() async {
        let session = LiveSession()
        await session.feed(system: TestAudio.silence(0.3) + say(question, seconds: 1.2))
        #expect(await session.finish() == [.final(.them, question)])
    }

    /// Nor is anything reported as a turn ending once Listen has been switched
    /// off — even for words that were still being recognised at that moment.
    @Test func noTurnEndsAreReportedAfterListenIsSwitchedOff() async {
        let gate = Gate()
        let transcriber = LiveTranscriber(recognize: { samples, isFinal in
            if isFinal { await gate.enterAndWait() }
            return await recognizer(samples, isFinal)
        })
        let audio = TestAudio.silence(0.5) + say(question) + TestAudio.silence(1.5)
        for start in stride(from: 0, to: audio.count, by: 1600) {
            await transcriber.append(Array(audio[start ..< min(start + 1600, audio.count)]), speaker: .them,
                                     at: Double(start + 1600) / 16_000)
        }
        await gate.waitUntilEntered()                      // they stopped a while ago; recognition is lagging
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)   // well after `finish()` below has begun
            await gate.release()
        }
        await transcriber.finish()
        var reported: [LiveTranscriber.Event] = []
        for await event in transcriber.events { reported.append(event) }
        #expect(milestones(reported) == [.final(.them, question)])
    }

    @Test func theUsersOwnTurnsEndTooButAnEchoIsNotATurn() async {
        let speaking = LiveSession()
        await speaking.feed(microphone: TestAudio.silence(0.5) + say(reply) + TestAudio.silence(1.5))
        #expect(await speaking.finish() == [.final(.me, reply), .turnEnded(.me)])

        let echoing = LiveSession()
        await echoing.feed(system: TestAudio.silence(0.5) + say(question) + TestAudio.silence(2.5),
                           microphone: TestAudio.silence(0.6) + say(question) + TestAudio.silence(2.4))
        #expect(await echoing.finish() == [.final(.them, question), .turnEnded(.them)])
    }

    @Test func soundThatProducesNoTextIsNotATurn() async {
        let session = LiveSession(recognize: { _, _ in "[MUSIC]" })
        await session.feed(system: TestAudio.silence(0.3) + say(question) + TestAudio.silence(1.5))
        #expect(await session.finish().isEmpty)
    }
}

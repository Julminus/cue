import Testing
import Foundation
@testable import OpenCluelyCore

/// Run a whole signal through a segmenter in capture-sized chunks.
private func segment(_ signal: [Float], chunk: Int = 1600, flush: Bool = false,
                     config: SpeechSegmenter.Config = .init()) -> [SpeechSegmenter.Event] {
    var segmenter = SpeechSegmenter(config: config)
    var events: [SpeechSegmenter.Event] = []
    var index = 0
    while index < signal.count {
        let end = min(index + chunk, signal.count)
        events += segmenter.append(Array(signal[index ..< end]))
        index = end
    }
    if flush { events += segmenter.flush() }
    return events
}

private func finals(_ events: [SpeechSegmenter.Event]) -> [[Float]] {
    events.compactMap { if case .final(let samples) = $0 { return samples } else { return nil } }
}

private func partials(_ events: [SpeechSegmenter.Event]) -> [[Float]] {
    events.compactMap { if case .partial(let samples) = $0 { return samples } else { return nil } }
}

struct SpeechSegmenterTests {

    @Test func silenceProducesNothing() {
        #expect(segment(TestAudio.silence(5)).isEmpty)
    }

    @Test func oneUtteranceBetweenPausesIsEmittedExactlyOnce() {
        let signal = TestAudio.silence(0.5) + TestAudio.tone(1.5) + TestAudio.silence(1.0)
        let utterances = finals(segment(signal))
        #expect(utterances.count == 1)
        // The speech plus a little context either side — not the whole second of silence.
        let length = TestAudio.seconds(utterances[0])
        #expect(length > 1.5 && length < 2.2)
    }

    @Test func aPauseSeparatesTwoUtterances() {
        let signal = TestAudio.silence(0.3) + TestAudio.tone(1.2) + TestAudio.silence(1.0)
                   + TestAudio.tone(0.8) + TestAudio.silence(1.0)
        #expect(finals(segment(signal)).count == 2)
    }

    /// The breath between two words must not chop a sentence in half.
    @Test func aShortGapDoesNotSplitAnUtterance() {
        let signal = TestAudio.tone(1.0) + TestAudio.silence(0.35) + TestAudio.tone(1.0) + TestAudio.silence(1.0)
        let utterances = finals(segment(signal))
        #expect(utterances.count == 1)
        #expect(TestAudio.seconds(utterances[0]) > 2.3)
    }

    @Test func aClickIsNotSpeech() {
        // Too short to even open an utterance.
        #expect(segment(TestAudio.silence(0.5) + TestAudio.tone(0.03) + TestAudio.silence(1.5)).isEmpty)
        // Long enough to open one, too short to be a word: discarded, never finalised.
        let events = segment(TestAudio.silence(0.5) + TestAudio.tone(0.1) + TestAudio.silence(1.5))
        #expect(finals(events).isEmpty)
        #expect(events == [.cancelled])
    }

    @Test func previewsGrowWhileSpeakingAndTheFinalComesLast() {
        let events = segment(TestAudio.silence(0.2) + TestAudio.tone(3.6) + TestAudio.silence(1.0))
        let previews = partials(events)
        #expect(previews.count >= 2)
        // Each preview is the same utterance, longer than the one before.
        for (earlier, later) in zip(previews, previews.dropFirst()) {
            #expect(later.count > earlier.count)
            #expect(Array(later.prefix(earlier.count)) == earlier)
        }
        guard case .final(let whole) = events.last else {
            Issue.record("expected the utterance to end with a final")
            return
        }
        #expect(whole.count >= previews.last!.count)
        #expect(finals(events).count == 1)
    }

    /// Someone who talks without pausing still gets transcribed in bounded
    /// pieces, and no audio is lost or repeated across the pieces.
    @Test func nonStopSpeechIsSplitWithoutLosingOrRepeatingAudio() {
        let speech = TestAudio.tone(40)
        let utterances = finals(segment(TestAudio.silence(0.5) + speech, flush: true))
        #expect(utterances.count >= 3)
        for utterance in utterances {
            #expect(TestAudio.seconds(utterance) <= 16.5)
        }
        let total = utterances.reduce(0) { $0 + $1.count }
        // All of the speech, plus at most the pre-roll captured before it began.
        #expect(total >= speech.count)
        #expect(total <= speech.count + 16_000 * 3 / 10)
    }

    @Test func aLongUtteranceEndsAtTheFirstBriefPause() {
        var config = SpeechSegmenter.Config()
        config.softMaxMs = 3_000
        let signal = TestAudio.tone(3.5) + TestAudio.silence(0.3) + TestAudio.tone(1.0) + TestAudio.silence(1.0)
        // 0.3 s would not normally end an utterance, but this one is already long.
        #expect(finals(segment(signal, config: config)).count == 2)
    }

    @Test func resultsDoNotDependOnHowTheAudioIsChunked() {
        let signal = TestAudio.silence(0.4) + TestAudio.tone(2.4) + TestAudio.silence(0.9)
                   + TestAudio.tone(1.1) + TestAudio.silence(0.9)
        let reference = segment(signal, chunk: 1600)
        #expect(segment(signal, chunk: 7) == reference)
        #expect(segment(signal, chunk: 4096) == reference)
        #expect(segment(signal, chunk: signal.count) == reference)
    }

    /// A microphone in a room is never silent. Steady background noise must not
    /// count as speech, and speech must still be found on top of it.
    @Test func steadyBackgroundNoiseIsNotSpeech() {
        let room = TestAudio.noise(6, amplitude: 0.02)
        #expect(finals(segment(room, flush: true)).isEmpty)

        let speech = TestAudio.silence(2) + TestAudio.tone(1.5) + TestAudio.silence(2.5)
        let utterances = finals(segment(TestAudio.mix(room, speech)))
        #expect(utterances.count == 1)
        #expect(TestAudio.seconds(utterances[0]) < 2.6)
    }

    /// Quiet audio (low system volume, a distant voice) is still speech as long
    /// as it stands clear of the background.
    @Test func quietSpeechIsStillDetected() {
        let signal = TestAudio.silence(0.5) + TestAudio.tone(1.5, amplitude: 0.012) + TestAudio.silence(1.0)
        #expect(finals(segment(signal)).count == 1)
    }

    @Test func stoppingMidSentenceStillDeliversIt() {
        let events = segment(TestAudio.silence(0.3) + TestAudio.tone(1.0), flush: true)
        #expect(finals(events).count == 1)
    }

    @Test func tracksWhetherSomeoneIsSpeaking() {
        var segmenter = SpeechSegmenter()
        _ = segmenter.append(TestAudio.silence(0.3))
        #expect(!segmenter.isSpeaking)
        #expect(segmenter.utteranceSeconds == 0)
        _ = segmenter.append(TestAudio.tone(1.0))
        #expect(segmenter.isSpeaking)
        #expect(segmenter.utteranceSeconds > 0.9)
        #expect(segmenter.level > 0.1)
        _ = segmenter.append(TestAudio.silence(1.0))
        #expect(!segmenter.isSpeaking)
    }

    /// Telling a breath from someone having stopped needs to know how long it
    /// has been quiet — including after the utterance itself has closed.
    @Test func tracksHowLongItHasBeenQuiet() {
        var segmenter = SpeechSegmenter()
        _ = segmenter.append(TestAudio.tone(1.0))
        #expect(segmenter.quietSeconds == 0)
        _ = segmenter.append(TestAudio.silence(0.4))
        #expect(segmenter.isSpeaking)                       // a breath: the utterance is still open
        #expect(abs(segmenter.quietSeconds - 0.4) < 0.03)
        _ = segmenter.append(TestAudio.silence(0.6))
        #expect(!segmenter.isSpeaking)                      // closed — and the count carries on
        #expect(abs(segmenter.quietSeconds - 1.0) < 0.03)
        _ = segmenter.append(TestAudio.tone(0.03) + TestAudio.silence(0.2))
        #expect(segmenter.quietSeconds > 1.2)               // a click is not speech
        _ = segmenter.append(TestAudio.tone(0.5))
        #expect(segmenter.quietSeconds == 0)
    }
}

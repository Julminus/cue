import Foundation

/// Turns two live audio streams — what the computer is playing ("them") and the
/// user's microphone ("me") — into a clean, speaker-labelled transcript.
///
/// Each stream is cut into utterances by a `SpeechSegmenter`. A finished
/// utterance is recognised once and committed; while it is still being spoken,
/// snapshots are recognised to drive a live preview that is replaced rather
/// than appended, so nothing is ever written twice. The speech recogniser is
/// injected, which keeps this type free of any audio or ML dependency.
///
/// It also says when a speaker has stopped talking (`turnEnded`): the moment
/// to answer the other side without waiting to be asked.
///
/// Create one per Listen session, feed it with `append`, call `tick` a few
/// times a second, read `events`, and call `finish()` when listening stops
/// (or `cancel()` to abandon whatever hasn't been transcribed yet).
public actor LiveTranscriber {
    public enum Event: Sendable, Equatable {
        /// The current guess at what `speaker` is in the middle of saying.
        /// An empty string means "nothing to preview" (clear the line).
        case partial(Speaker, String)
        /// A finished utterance.
        case final(Speaker, String)
        /// `speaker` has stopped talking: everything they said has been
        /// delivered as `final`, and they have been quiet since — long enough
        /// for it to be a pause for a reply rather than a breath. Sent once per
        /// stretch of speech, and never for speech that produced no text.
        case turnEnded(Speaker)
    }

    /// Converts 16 kHz mono audio to text. `isFinal` is false for live
    /// previews, where speed matters more than polish.
    public typealias Recognizer = @Sendable (_ samples: [Float], _ isFinal: Bool) async -> String

    /// Transcript events, in order. Ends after `finish()`.
    public nonisolated let events: AsyncStream<Event>

    private let eventContinuation: AsyncStream<Event>.Continuation
    private let recognize: Recognizer
    private let sampleRate: Double

    private struct Utterance {
        let speaker: Speaker
        let samples: [Float]
        let start: TimeInterval
        let end: TimeInterval
        let generation: Int
    }

    private enum Job {
        case final(Utterance)
        case partial(Speaker, samples: [Float], time: TimeInterval, generation: Int)
    }

    private var segmenters: [Speaker: SpeechSegmenter]
    private var lastAudioTime: [Speaker: TimeInterval] = [:]
    /// Finished utterances waiting to be recognised, oldest first.
    private var finals: [Utterance] = []
    /// The newest snapshot of each utterance in progress (older ones are stale).
    private var pendingPartial: [Speaker: (samples: [Float], time: TimeInterval)] = [:]
    /// Counts utterances per speaker, so a preview can be matched to its utterance.
    private var generation: [Speaker: Int] = [.them: 0, .me: 0]
    private var shownPreviewGeneration: [Speaker: Int] = [:]
    private var lastPreviewText: [Speaker: String] = [:]
    /// What the computer was recently heard saying — the reference for echo checks.
    private var systemHeard: [(start: TimeInterval, end: TimeInterval, text: String)] = []
    /// The latest preview of the computer's current utterance: its text and the
    /// span of audio it covers. Cleared once that utterance's final text is in.
    private var systemPreview: (text: String, start: TimeInterval, time: TimeInterval)?
    /// The latest moment known, from audio or from `tick` — the clock that
    /// keeps moving even when one source has stopped delivering audio.
    private var now: TimeInterval = 0
    private let quietTimeout: TimeInterval
    private let turnEndSilence: TimeInterval
    /// Sources that delivered audio since the last `tick`, the time of that
    /// tick, and since when each source has been observed delivering nothing.
    private var heardSinceTick: Set<Speaker> = []
    private var lastTick: TimeInterval?
    private var quietSince: [Speaker: TimeInterval] = [:]
    /// Speakers with text in the transcript whose `turnEnded` is still to come.
    private var midTurn: Set<Speaker> = []
    /// Whose finished utterance is being recognised at this moment, if any.
    private var recognising: Speaker?
    private var draining = false
    private var finishing = false
    private var cancelled = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - quietTimeout: How long a source may deliver nothing, in the middle
    ///     of an utterance, before that utterance is taken to be over.
    ///   - turnEndSilence: How long a speaker must have been quiet for it to
    ///     count as having stopped talking. Defaults to the pause that ends an
    ///     utterance, so a turn normally ends the moment its last words have
    ///     been recognised.
    public init(config: SpeechSegmenter.Config = .init(), quietTimeout: TimeInterval = 1.0,
                turnEndSilence: TimeInterval? = nil, recognize: @escaping Recognizer) {
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        self.events = stream
        self.eventContinuation = continuation
        self.recognize = recognize
        self.sampleRate = Double(config.sampleRate)
        self.quietTimeout = quietTimeout
        self.turnEndSilence = turnEndSilence ?? Double(config.endSilenceMs) / 1000
        self.segmenters = [.them: SpeechSegmenter(config: config), .me: SpeechSegmenter(config: config)]
    }

    /// Feed the next chunk of 16 kHz mono audio from one source.
    /// - Parameter time: When the chunk was captured (any monotonic clock, in
    ///   seconds, shared by both sources). Used to tell which speech overlapped.
    public func append(_ samples: [Float], speaker: Speaker, at time: TimeInterval) {
        guard !finishing else { return }
        lastAudioTime[speaker] = time
        now = max(now, time)
        heardSinceTick.insert(speaker)
        quietSince[speaker] = nil
        let produced = segmenters[speaker]?.append(samples) ?? []
        handle(produced, speaker: speaker, time: time)
        endTurnIfQuiet(speaker)
        startDraining()
    }

    /// Tell the transcriber what time it is (same clock as `append`). Call it a
    /// few times a second.
    ///
    /// An utterance normally ends when the audio goes quiet — but that needs
    /// audio to keep arriving. A source can instead simply stop: capture was
    /// interrupted, or the system delivers nothing at all while nothing is
    /// playing. Without a clock, the phrase being spoken at that moment would
    /// stay open, never reach the transcript, and (for the meeting audio) hold
    /// back the microphone's phrases that are waiting to be compared with it.
    ///
    /// "Quiet" is judged by whether any audio ARRIVED between ticks — not by
    /// comparing the clock with the audio's own timestamps. Audio can reach the
    /// transcriber late (a busy main thread, a backlog being worked through);
    /// its timestamps then lag the clock, and mistaking that lag for silence
    /// would chop a sentence into fragments while it is still being spoken.
    public func tick(at time: TimeInterval) {
        guard !finishing else { return }
        now = max(now, time)
        let previousTick = lastTick ?? time
        lastTick = time
        for speaker in Speaker.allCases {
            if heardSinceTick.contains(speaker) {
                quietSince[speaker] = nil
                continue
            }
            // Nothing since the previous tick: quiet from then at the latest.
            let since = quietSince[speaker] ?? previousTick
            quietSince[speaker] = since
            guard segmenters[speaker]?.isSpeaking == true, time - since >= quietTimeout else { continue }
            let produced = segmenters[speaker]?.flush() ?? []
            // The phrase ended when its audio did.
            handle(produced, speaker: speaker, time: lastAudioTime[speaker] ?? time)
        }
        heardSinceTick.removeAll()
        for speaker in Speaker.allCases { endTurnIfQuiet(speaker) }
        startDraining()
    }

    /// Listening has stopped: close any utterance still open, recognise
    /// everything outstanding, then end `events`.
    public func finish() async {
        guard !finishing else { return }
        finishing = true
        for speaker in Speaker.allCases {
            let produced = segmenters[speaker]?.flush() ?? []
            handle(produced, speaker: speaker, time: lastAudioTime[speaker] ?? 0)
        }
        pendingPartial.removeAll()
        startDraining()
        if draining {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        eventContinuation.finish()
    }

    /// Stop at once: forget everything not yet recognised and end `events`.
    /// For when the audio captured so far is no longer wanted (the session was
    /// ended, or the speech model never finished loading).
    public func cancel() {
        finishing = true
        cancelled = true
        finals.removeAll()
        pendingPartial.removeAll()
        eventContinuation.finish()
    }

    /// Wait until everything fed so far has been recognised, without ending
    /// the session. (Tests use it to look at what has been reported so far.)
    func settled() async {
        if draining {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    // MARK: - Segmenter events

    private func handle(_ produced: [SpeechSegmenter.Event], speaker: Speaker, time: TimeInterval) {
        for event in produced {
            switch event {
            case .partial(let samples):
                pendingPartial[speaker] = (samples, time)
            case .final(let samples):
                pendingPartial[speaker] = nil
                let current = generation[speaker, default: 0]
                generation[speaker] = current + 1
                let duration = Double(samples.count) / sampleRate
                finals.append(Utterance(speaker: speaker, samples: samples,
                                        start: time - duration, end: time, generation: current))
                // If recognition can't keep up, shed the oldest audio rather
                // than fall ever further behind the conversation.
                if finals.count > 24 { finals.removeFirst(finals.count - 24) }
            case .cancelled:
                pendingPartial[speaker] = nil
                let current = generation[speaker, default: 0]
                generation[speaker] = current + 1
                clearPreview(speaker, ifGeneration: current)
                if speaker == .them { systemPreview = nil }
            }
        }
    }

    // MARK: - Recognition queue

    private func startDraining() {
        guard !draining else { return }
        draining = true
        Task { await self.drain() }
    }

    private func drain() async {
        while let job = nextJob() {
            switch job {
            case .final(let utterance):
                recognising = utterance.speaker
                let text = TranscriptCleaner.clean(await recognize(utterance.samples, true))
                recognising = nil
                guard !cancelled else { continue }
                commit(utterance, text: text)
                endTurnIfQuiet(utterance.speaker)
            case .partial(let speaker, let samples, let time, let generation):
                let text = TranscriptCleaner.clean(await recognize(samples, false))
                // The utterance may have finished while this was being recognised;
                // its final text is on the way, so a stale preview is dropped.
                guard self.generation[speaker] == generation, !finishing else { continue }
                preview(speaker, text: text, samples: samples.count, time: time, generation: generation)
            }
        }
        draining = false
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func nextJob() -> Job? {
        // 1. The other side of the conversation comes first: it is what the user
        //    needs help with, and what microphone echo is checked against.
        if let index = finals.firstIndex(where: { $0.speaker == .them }) {
            return .final(finals.remove(at: index))
        }
        // 2. Microphone utterances, once it is known what the computer was
        //    playing while they were spoken.
        if let index = finals.firstIndex(where: { $0.speaker == .me && isReady($0) }) {
            return .final(finals.remove(at: index))
        }
        // 3. Live previews.
        for speaker in [Speaker.them, .me] {
            if let partial = pendingPartial.removeValue(forKey: speaker) {
                return .partial(speaker, samples: partial.samples, time: partial.time,
                                generation: generation[speaker, default: 0])
            }
        }
        return nil
    }

    /// A microphone utterance can be judged (real speech or echo?) once the
    /// computer's audio from the same moment has been recognised.
    private func isReady(_ utterance: Utterance) -> Bool {
        if finishing { return true }
        guard let system = segmenters[.them], system.isSpeaking,
              let systemLast = lastAudioTime[.them] else { return true }
        // The computer only started talking after this utterance had ended.
        if systemLast - system.utteranceSeconds > utterance.end + 0.3 { return true }
        // A preview of the computer's speech already covers this utterance.
        if let systemPreview, systemPreview.time >= utterance.end { return true }
        // Never hold the user's words back for long (e.g. music that never
        // produces a transcript to compare against).
        return now - utterance.end > 4
    }

    // MARK: - Results

    private func commit(_ utterance: Utterance, text: String) {
        clearPreview(utterance.speaker, ifGeneration: utterance.generation)
        switch utterance.speaker {
        case .them:
            // Any preview on file belongs to this utterance (finished utterances
            // are always recognised before a newer one's previews); its text is
            // superseded by the final below.
            systemPreview = nil
            guard !text.isEmpty else { return }
            systemHeard.append((utterance.start, utterance.end, text))
            systemHeard.removeAll { $0.end < utterance.end - 60 }
            eventContinuation.yield(.final(.them, text))
        case .me:
            guard !text.isEmpty,
                  !isEcho(text, start: utterance.start, end: utterance.end) else { return }
            eventContinuation.yield(.final(.me, text))
        }
        midTurn.insert(utterance.speaker)
    }

    /// Report that `speaker` has stopped talking, as soon as that is certain:
    /// all they said is in the transcript, they haven't started another phrase,
    /// and they have been quiet for `turnEndSilence`.
    ///
    /// Checked whenever any of that may have changed — audio arrived, the clock
    /// moved, a phrase was recognised. The wait for quiet matters for a long
    /// utterance, which is cut at a mere breath: the speaker carrying on after
    /// that breath must not be mistaken for them having finished.
    private func endTurnIfQuiet(_ speaker: Speaker) {
        guard midTurn.contains(speaker), !finishing,
              let segmenter = segmenters[speaker], !segmenter.isSpeaking,
              recognising != speaker, !finals.contains(where: { $0.speaker == speaker }) else { return }
        // Quiet is silence in the audio itself, plus any time during which the
        // source delivered no audio at all.
        var quiet = segmenter.quietSeconds
        if let since = quietSince[speaker], let lastTick { quiet += max(0, lastTick - since) }
        guard quiet >= turnEndSilence else { return }
        midTurn.remove(speaker)
        eventContinuation.yield(.turnEnded(speaker))
    }

    private func preview(_ speaker: Speaker, text: String, samples: Int, time: TimeInterval, generation: Int) {
        var visible = text
        let start = time - Double(samples) / sampleRate
        switch speaker {
        case .them:
            systemPreview = (text, start, time)
        case .me:
            // Don't flash the microphone's copy of what the speakers are playing.
            // If the computer was playing something at that moment and its text
            // isn't known yet, it can't be judged — so it isn't shown yet.
            if systemTextIsPending(start: start, end: time) || isEcho(text, start: start, end: time) {
                visible = ""
            }
        }
        guard lastPreviewText[speaker, default: ""] != visible else { return }
        lastPreviewText[speaker] = visible
        shownPreviewGeneration[speaker] = visible.isEmpty ? nil : generation
        eventContinuation.yield(.partial(speaker, visible))
    }

    /// Remove the live preview of an utterance that has now ended — unless a
    /// newer utterance by the same speaker has already replaced it.
    private func clearPreview(_ speaker: Speaker, ifGeneration generation: Int) {
        guard shownPreviewGeneration[speaker] == generation else { return }
        shownPreviewGeneration[speaker] = nil
        lastPreviewText[speaker] = ""
        eventContinuation.yield(.partial(speaker, ""))
    }

    /// Was this microphone speech just the computer's own audio being picked up?
    private func isEcho(_ text: String, start: TimeInterval, end: TimeInterval) -> Bool {
        var heard = systemHeard
            .filter { $0.end >= start - 1.5 && $0.start <= end + 1.5 }
            .map(\.text)
        if let systemPreview, systemPreview.time >= start - 1.5, systemPreview.start <= end + 1.5 {
            heard.append(systemPreview.text)
        }
        guard !heard.isEmpty else { return false }
        return EchoDetector.isEcho(microphone: text, system: heard.joined(separator: " "))
    }

    /// True while the computer was playing something during `start…end` whose
    /// text hasn't been recognised yet — either a finished utterance still in
    /// the queue, or one in progress that has had no preview so far.
    private func systemTextIsPending(start: TimeInterval, end: TimeInterval) -> Bool {
        if finals.contains(where: { $0.speaker == .them && $0.end >= start - 1.5 && $0.start <= end + 1.5 }) {
            return true
        }
        guard systemPreview == nil, let system = segmenters[.them], system.isSpeaking,
              let systemLast = lastAudioTime[.them] else { return false }
        return systemLast - system.utteranceSeconds <= end + 1.5
    }
}

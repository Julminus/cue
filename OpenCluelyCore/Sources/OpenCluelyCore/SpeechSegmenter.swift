import Foundation

/// Cuts a continuous stream of 16 kHz mono audio into utterances.
///
/// Speech recognition works on whole phrases: feed it a window that starts or
/// ends mid-word and it mishears, and feed it overlapping windows and the same
/// words come back again and again. So instead of a fixed sliding window, this
/// watches the loudness of the audio, opens an utterance when someone starts
/// talking and closes it at the next pause. While an utterance is still being
/// spoken it periodically offers a snapshot, so a live preview can be shown and
/// then replaced — never appended twice.
///
/// "Loud" is judged relative to the background level, which is tracked
/// continuously, so the same code works for a silent digital source (meeting
/// audio) and for a microphone in a room with a fan running.
public struct SpeechSegmenter: Sendable {
    public struct Config: Sendable {
        public var sampleRate = 16_000
        public var frameMs = 20
        /// A frame quieter than this (RMS) is never speech.
        public var minThreshold: Float = 0.003
        /// A frame louder than this is always speech, however noisy the background.
        public var maxThreshold: Float = 0.05
        /// How far above the background a frame must be to count as speech.
        public var noiseRatio: Float = 3.0
        /// The background level is the quietest moment within this window.
        public var noiseWindowMs = 1_500
        /// Sustained loudness needed to open an utterance (ignores clicks).
        public var startMs = 60
        /// A pause this long closes the utterance.
        public var endSilenceMs = 700
        /// Once an utterance is this long, a much shorter pause closes it…
        public var softMaxMs = 9_000
        public var softEndSilenceMs = 260
        /// …and at this length it is split regardless, at its quietest recent moment.
        public var hardMaxMs = 16_000
        /// Audio kept from just before the utterance opened, so first syllables aren't clipped.
        public var preRollMs = 300
        /// Silence kept after the last word.
        public var trailingMs = 200
        /// Utterances with less actual sound than this are discarded as noise.
        public var minSpeechMs = 160
        /// How often a snapshot of the utterance in progress is offered.
        public var partialIntervalMs = 1_000
        /// No snapshot until at least this much has been captured.
        public var minPartialMs = 700

        public init() {}
    }

    public enum Event: Sendable, Equatable {
        /// Everything captured so far of the utterance still being spoken.
        case partial([Float])
        /// A complete utterance.
        case final([Float])
        /// The utterance in progress turned out to be a noise blip — forget it.
        case cancelled
    }

    private let config: Config
    private let frameSize: Int

    private var carry: [Float] = []          // samples that don't yet fill a frame
    private var preRoll: [Float] = []        // the most recent audio while idle
    private var utterance: [Float] = []
    private var frameLevels: [Float] = []    // loudness of each frame appended to `utterance`
    private var leadIn = 0                   // samples in `utterance` that precede frameLevels[0]
    private var recentLevels: [Float] = []   // sliding window for the background estimate
    private var inSpeech = false
    private var loudRun = 0
    private var silentRun = 0
    private var loudFrames = 0
    private var samplesSincePartial = 0
    private var framesSinceSpeech = 0        // frames heard since the last one that was speech

    /// Loudness (RMS, 0…1) of the most recent frame — for a level meter.
    public private(set) var level: Float = 0

    public init(config: Config = Config()) {
        self.config = config
        self.frameSize = max(1, config.sampleRate * config.frameMs / 1000)
    }

    /// Whether an utterance is currently open.
    public var isSpeaking: Bool { inSpeech }

    /// Length of the utterance in progress, in seconds (0 when idle).
    public var utteranceSeconds: Double {
        inSpeech ? Double(utterance.count) / Double(config.sampleRate) : 0
    }

    /// How much audio has gone by since speech was last heard, in seconds. It
    /// keeps counting after an utterance has closed, so it tells a breath from
    /// someone having stopped talking. Sounds too brief to open an utterance
    /// don't reset it.
    public var quietSeconds: Double {
        Double(framesSinceSpeech * config.frameMs) / 1000
    }

    /// Feed the next chunk of audio; returns whatever it completed.
    public mutating func append(_ samples: [Float]) -> [Event] {
        carry.append(contentsOf: samples)
        var events: [Event] = []
        var offset = 0
        while carry.count - offset >= frameSize {
            process(carry[offset ..< offset + frameSize], into: &events)
            offset += frameSize
        }
        carry.removeFirst(offset)
        return events
    }

    /// The stream is ending: close the utterance in progress, if any.
    public mutating func flush() -> [Event] {
        var events: [Event] = []
        if inSpeech { finish(into: &events) }
        carry.removeAll()
        return events
    }

    // MARK: - Per-frame logic

    private mutating func process(_ frame: ArraySlice<Float>, into events: inout [Event]) {
        let rms = Self.rms(frame)
        level = rms

        // Background level = the quietest moment in the last second or so. Even
        // continuous talk dips to the room's noise floor between syllables, so
        // this follows the room without being dragged up by the speech itself.
        recentLevels.append(rms)
        let window = max(1, config.noiseWindowMs / config.frameMs)
        if recentLevels.count > window { recentLevels.removeFirst(recentLevels.count - window) }
        let background = recentLevels.min() ?? 0
        let openThreshold = min(max(config.minThreshold, background * config.noiseRatio), config.maxThreshold)
        // Staying in speech is easier than entering it, so soft word endings
        // don't chop a phrase in two.
        let loud = rms > (inSpeech ? openThreshold * 0.6 : openThreshold)

        guard inSpeech else {
            preRoll.append(contentsOf: frame)
            let keep = config.preRollMs * config.sampleRate / 1000
            if preRoll.count > keep { preRoll.removeFirst(preRoll.count - keep) }

            framesSinceSpeech += 1
            loudRun = loud ? loudRun + 1 : 0
            if loudRun * config.frameMs >= config.startMs {
                inSpeech = true
                framesSinceSpeech = 0
                utterance = preRoll            // includes the frames that tripped the gate
                leadIn = utterance.count
                preRoll.removeAll(keepingCapacity: true)
                frameLevels.removeAll(keepingCapacity: true)
                loudFrames = loudRun
                loudRun = 0
                silentRun = 0
                samplesSincePartial = 0
            }
            return
        }

        utterance.append(contentsOf: frame)
        frameLevels.append(rms)
        samplesSincePartial += frameSize
        if loud {
            loudFrames += 1
            silentRun = 0
            framesSinceSpeech = 0
        } else {
            silentRun += 1
            framesSinceSpeech += 1
        }

        let lengthMs = utterance.count * 1000 / config.sampleRate
        let silenceMs = silentRun * config.frameMs
        let neededSilence = lengthMs >= config.softMaxMs ? config.softEndSilenceMs : config.endSilenceMs
        if silenceMs >= neededSilence {
            finish(into: &events)
        } else if lengthMs >= config.hardMaxMs {
            split(into: &events)
        } else if samplesSincePartial * 1000 / config.sampleRate >= config.partialIntervalMs,
                  lengthMs >= config.minPartialMs,
                  silenceMs < 300 {   // a pause this long means the final is about to arrive anyway
            samplesSincePartial = 0
            events.append(.partial(utterance))
        }
    }

    /// Close the utterance at a pause.
    private mutating func finish(into events: inout [Event]) {
        var audio = utterance
        let silentSamples = silentRun * frameSize
        let keep = config.trailingMs * config.sampleRate / 1000
        if silentSamples > keep { audio.removeLast(min(audio.count, silentSamples - keep)) }

        let spokenMs = loudFrames * config.frameMs
        events.append(spokenMs >= config.minSpeechMs ? .final(audio) : .cancelled)

        // Whatever came after the last word becomes the pre-roll of the next one.
        let preRollSamples = config.preRollMs * config.sampleRate / 1000
        preRoll = Array(utterance.suffix(min(preRollSamples, silentSamples)))
        utterance.removeAll(keepingCapacity: true)
        frameLevels.removeAll(keepingCapacity: true)
        leadIn = 0
        inSpeech = false
        loudRun = 0
        silentRun = 0
        loudFrames = 0
        samplesSincePartial = 0
    }

    /// The utterance has run too long without a pause: cut it at the quietest
    /// moment of its last two seconds and carry the remainder into the next one.
    private mutating func split(into events: inout [Event]) {
        let searchFrames = min(frameLevels.count, 2_000 / config.frameMs)
        let searchStart = frameLevels.count - searchFrames
        var quietest = frameLevels.count - 1
        for index in searchStart ..< frameLevels.count where frameLevels[index] < frameLevels[quietest] {
            quietest = index
        }
        let cut = min(utterance.count, leadIn + (quietest + 1) * frameSize)

        events.append(.final(Array(utterance[..<cut])))

        utterance = Array(utterance[cut...])
        frameLevels = Array(frameLevels[(quietest + 1)...])
        leadIn = 0
        loudFrames = frameLevels.filter { $0 > config.minThreshold }.count
        silentRun = min(silentRun, frameLevels.count)
        samplesSincePartial = 0
    }

    private static func rms(_ frame: ArraySlice<Float>) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in frame { sum += sample * sample }
        return (sum / Float(frame.count)).squareRoot()
    }
}

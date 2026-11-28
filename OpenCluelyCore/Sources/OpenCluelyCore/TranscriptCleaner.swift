import Foundation

/// Tidies raw speech-recognition output before it is shown or used as context.
public enum TranscriptCleaner {
    /// Phrases whisper is known to invent when given silence or noise (they come
    /// from the subtitle files it was trained on). Compared after normalising.
    private static let hallucinations: Set<String> = [
        "you",
        "please subscribe",
        "subtitles by the amara org community",
    ]
    private static let hallucinatedOpenings = [
        "thanks for watching",
        "thank you for watching",
        "thank you so much for watching",
    ]

    /// Strip non-speech annotations such as `[MUSIC]`, `(grunting)`,
    /// `[BLANK_AUDIO]` or `*screams*`, collapse whitespace, and return an empty
    /// string when nothing was actually said.
    public static func clean(_ text: String) -> String {
        var s = text
        for pattern in ["\\[[^\\]]*\\]", "\\([^\\)]*\\)", "\\*[^\\*]*\\*", "[♪♫]+"] {
            s = s.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        // Stray punctuation left at the start where a tag was removed.
        s = String(s.drop(while: { " -–—>.,".contains($0) }))
        s = s.trimmingCharacters(in: .whitespaces)

        let words = EchoDetector.words(s)
        guard !words.isEmpty else { return "" }
        let normalized = words.joined(separator: " ")
        if hallucinations.contains(normalized) { return "" }
        if hallucinatedOpenings.contains(where: normalized.hasPrefix) { return "" }
        return s
    }
}

/// Recognises the microphone picking up the computer's own speakers.
///
/// Without headphones, whatever the other person says comes out of the speakers
/// and straight back into the microphone, so the same sentence would be
/// transcribed twice — once as "Them" and once, wrongly, as "Me". Comparing the
/// words is enough to tell: an echo repeats what the computer just played.
public enum EchoDetector {
    /// Lower-cased words with punctuation removed.
    public static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// The fraction (0…1) of the microphone's words that also occur in what the
    /// computer was playing at the time.
    public static func overlap(microphone: String, system: String) -> Double {
        let micWords = words(microphone)
        guard !micWords.isEmpty else { return 0 }
        var available: [String: Int] = [:]
        for word in words(system) { available[word, default: 0] += 1 }
        var matched = 0
        for word in micWords {
            if let count = available[word], count > 0 {
                available[word] = count - 1
                matched += 1
            }
        }
        return Double(matched) / Double(micWords.count)
    }

    public static func isEcho(microphone: String, system: String, threshold: Double = 0.6) -> Bool {
        overlap(microphone: microphone, system: system) >= threshold
    }
}

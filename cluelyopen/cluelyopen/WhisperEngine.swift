//
//  WhisperEngine.swift
//  cluelyopen
//
//  On-device speech recognition: owns the bundled whisper.cpp model (via
//  SwiftWhisper, Core ML accelerated) and turns one clip of 16 kHz mono audio
//  into text.
//
//  Deciding WHAT to recognise and when — cutting the live audio into
//  utterances, previews vs. finished phrases, microphone echo — is the job of
//  OpenCluelyCore's LiveTranscriber. This type is only the recogniser it calls.
//

import Foundation
import SwiftWhisper
internal import whisper_cpp

nonisolated final class WhisperEngine: @unchecked Sendable {
    enum LoadError: LocalizedError {
        case notAModel(String)

        var errorDescription: String? {
            switch self {
            case .notAModel(let name):
                return "\(name) is not a usable whisper model file (it may be incomplete). Download it again — see the README."
            }
        }
    }

    /// e.g. "base.en"
    let modelName: String
    /// The language setting this engine was loaded with.
    let language: String

    private let whisper: Whisper
    private let gate = AsyncGate()

    // MARK: - Bundled models

    /// Names of the whisper models shipped inside the app, e.g. ["base.en"].
    static func bundledModels(in bundle: Bundle = .main) -> [String] {
        (bundle.urls(forResourcesWithExtension: "bin", subdirectory: nil) ?? [])
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { $0.hasPrefix("ggml-") }
            .map { String($0.dropFirst("ggml-".count)) }
            .sorted()
    }

    static func modelURL(named name: String, in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "ggml-\(name)", withExtension: "bin")
    }

    /// English-only models are named "<size>.en"; everything else understands
    /// many languages.
    static func isMultilingual(_ modelName: String) -> Bool {
        !modelName.hasSuffix(".en") && !modelName.contains(".en-")
    }

    // MARK: - Loading

    /// Load a model without blocking the caller's thread. Reading the weights
    /// and preparing the Core ML encoder takes a second or two (longer the very
    /// first time, while macOS compiles the encoder for the Neural Engine).
    static func load(modelURL: URL, name: String, language: String) async throws -> WhisperEngine {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try WhisperEngine(modelURL: modelURL, name: name,
                                                                     language: language))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private init(modelURL: URL, name: String, language: String) throws {
        // whisper.cpp returns NULL for a file it can't use — not a model at all,
        // or one whose download was cut short — and the Swift wrapper would
        // crash on that. So make sure it loads before handing it over.
        guard Self.looksLikeModel(modelURL), Self.canBeLoaded(modelURL) else {
            throw LoadError.notAModel(modelURL.lastPathComponent)
        }

        let params = WhisperParams(strategy: .greedy)
        params.language = Self.isMultilingual(name)
            ? (WhisperLanguage(rawValue: language) ?? .auto)
            : .english
        params.translate = false
        params.no_context = true          // each utterance stands alone
        params.suppress_blank = true
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false

        self.whisper = Whisper(fromFileURL: modelURL, withParams: params)
        self.modelName = name
        self.language = language
    }

    /// A ggml model file starts with the magic number 0x67676d6c ("ggml").
    private static func looksLikeModel(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return [UInt8](head) == [0x6c, 0x6d, 0x67, 0x67]
    }

    /// Have whisper.cpp read the whole file (weights only — no Core ML set-up),
    /// which is how a truncated download is caught. Adds a fraction of a second
    /// to the one load per app run.
    private static func canBeLoaded(_ url: URL) -> Bool {
        guard let context = url.path.withCString({ whisper_init_from_file_no_state($0) }) else { return false }
        whisper_free(context)
        return true
    }

    // MARK: - Recognition

    /// Recognise one clip of 16 kHz mono audio. Calls are run one at a time.
    /// - Parameter isFinal: `false` for live previews, which skip whisper's
    ///   slow retry passes — a preview is replaced a second later anyway.
    func transcribe(_ samples: [Float], isFinal: Bool) async -> String {
        guard !samples.isEmpty else { return "" }
        await gate.enter()
        let text = await recognise(Self.padded(samples), isFinal: isFinal)
        await gate.leave()
        return text
    }

    private func recognise(_ samples: [Float], isFinal: Bool) async -> String {
        // On hard audio whisper re-decodes at rising temperatures (up to five
        // extra passes). Worth it for the committed text, not for a preview.
        whisper.params.temperature_inc = isFinal ? 0.4 : 0

        // SwiftWhisper clears its "busy" flag a moment after delivering a
        // result, so a call made immediately afterwards can be turned away.
        for _ in 0 ..< 40 {
            do {
                let segments = try await whisper.transcribe(audioFrames: samples)
                return segments.map(\.text).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } catch WhisperError.instanceBusy {
                try? await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                NSLog("Cue whisper error: %@", String(describing: error))
                return ""
            }
        }
        NSLog("Cue whisper: recogniser stayed busy; skipping this clip")
        return ""
    }

    /// whisper.cpp silently returns nothing for clips shorter than one second,
    /// which would lose every "Yes." and "Okay." — so short clips are padded
    /// with silence.
    private static func padded(_ samples: [Float]) -> [Float] {
        let minimum = 16_000 * 5 / 4   // 1.25 s
        guard samples.count < minimum else { return samples }
        return samples + [Float](repeating: 0, count: minimum - samples.count)
    }
}

/// Lets one caller through at a time, in arrival order.
private actor AsyncGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

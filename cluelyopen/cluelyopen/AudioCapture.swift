//
//  AudioCapture.swift
//  cluelyopen
//
//  The two audio sources behind Listen, both delivered as 16 kHz mono Float32
//  (the format whisper needs):
//
//    • SystemAudioCapture — everything the Mac is playing (the other side of a
//      call), via ScreenCaptureKit. Needs the Screen Recording permission.
//    • MicrophoneCapture  — the user's own voice, via AVCapture. Needs the
//      Microphone permission.
//
//  Both hand their audio to a callback on a background queue and report it if
//  capture stops on its own (device unplugged, sharing stopped from the menu bar).
//

import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import Security
import OpenCluelyCore

/// A slice of captured audio, ready for the transcriber.
nonisolated struct AudioChunk: Sendable {
    let samples: [Float]
    /// Whose audio this is: `.them` for system audio, `.me` for the microphone.
    let speaker: Speaker
    /// When it was captured (system uptime, seconds) — shared by both sources.
    let time: TimeInterval
}

// MARK: - Format conversion

/// Converts whatever PCM format a capture API delivers into 16 kHz mono
/// Float32. Keeps resampler state between calls, so consecutive buffers join
/// seamlessly. Not thread-safe: use one per source, from that source's queue.
nonisolated final class PCMResampler {
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!
    /// Called once with a description of the incoming format (for diagnostics).
    var onFirstFormat: ((String) -> Void)?

    func convert(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard sampleBuffer.isValid, CMSampleBufferGetNumSamples(sampleBuffer) > 0,
              let input = Self.pcmBuffer(from: sampleBuffer) else { return nil }

        if converter == nil || converter?.inputFormat != input.format {
            onFirstFormat?("\(Int(input.format.sampleRate)) Hz, \(input.format.channelCount) ch")
            onFirstFormat = nil
            let made = AVAudioConverter(from: input.format, to: target)
            // Mix all channels into the mono output. Without this the converter
            // keeps only the first channel and anything panned elsewhere is lost.
            made?.downmix = true
            converter = made
        }
        guard let converter else { return nil }

        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, let channel = output.floatChannelData else { return nil }
        let count = Int(output.frameLength)
        guard count > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: channel[0], count: count))
    }

    /// Wrap a CMSampleBuffer's audio in an AVAudioPCMBuffer of its native format.
    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd) else { return nil }

        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        return status == noErr ? pcm : nil
    }
}

// MARK: - System audio

nonisolated final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case noDisplay
        var errorDescription: String? { "macOS reports no active display — is the screen locked or asleep?" }
    }

    private let queue = DispatchQueue(label: "cue.audio.system")
    private let videoQueue = DispatchQueue(label: "cue.audio.video")
    private let resampler = PCMResampler()
    // Everything below is touched only on `queue`.
    private var stream: SCStream?
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private var onStopped: (@Sendable (Error?) -> Void)?

    /// Start capturing. `onSamples` is called on a background queue;
    /// `onStopped` if capture ends without `stop()` having been called.
    /// Throws `CancellationError` if `stop()` was called while it was starting.
    func start(onSamples: @escaping @Sendable ([Float]) -> Void,
               onStopped: @escaping @Sendable (Error?) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw CaptureError.noDisplay }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        // Audio is all we want, but ScreenCaptureKit always produces video too,
        // so that is kept as small and slow as it will go.
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 5

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        // The video frames need a consumer too, or the console fills with
        // "stream output NOT found. Dropping frame". They are ignored below.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)

        // Make this THE stream before it starts, so its first buffers are
        // accepted — and nothing from an earlier stream is any longer.
        let previous: SCStream? = queue.sync {
            let previous = self.stream
            self.stream = stream
            self.onSamples = onSamples
            self.onStopped = onStopped
            self.resampler.onFirstFormat = { NSLog("Cue audio: system audio arriving (%@)", $0) }
            return previous
        }
        if let previous { try? await previous.stopCapture() }

        do {
            try await stream.startCapture()
        } catch {
            queue.sync { self.forget(stream) }
            throw error
        }
        // stop() may have been called while the stream was starting; it could
        // not stop a stream that wasn't running yet, so finish the job here.
        if !queue.sync(execute: { self.stream === stream }) {
            try? await stream.stopCapture()
            throw CancellationError()
        }
    }

    func stop() async {
        // Forgetting the stream first means its late buffers, and the stop
        // notification itself, are not mistaken for an unexpected stop.
        let current: SCStream? = queue.sync {
            let current = self.stream
            self.stream = nil
            self.onSamples = nil
            self.onStopped = nil
            return current
        }
        if let current { try? await current.stopCapture() }
    }

    /// On `queue`: drop `stream` and its callbacks, if it is still the current one.
    private func forget(_ stream: SCStream) {
        guard self.stream === stream else { return }
        self.stream = nil
        onSamples = nil
        onStopped = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Audio arrives on `queue`. (The video frames arrive elsewhere and get
        // no further than the first condition.)
        guard type == .audio, stream === self.stream, let onSamples,
              let samples = resampler.convert(sampleBuffer) else { return }
        onSamples(samples)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            // A stream that was stopped on purpose, or replaced, is expected to
            // end; only the current one ending is news.
            guard stream === self.stream else { return }
            let callback = self.onStopped
            self.forget(stream)
            callback?(error)
        }
    }
}

// MARK: - Microphone

nonisolated final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case noDevice
        case cannotUseDevice(String)

        var errorDescription: String? {
            switch self {
            case .noDevice: return "No microphone was found."
            case .cannotUseDevice(let name): return "The microphone “\(name)” can't be used right now."
            }
        }
    }

    private let queue = DispatchQueue(label: "cue.audio.microphone")
    private let resampler = PCMResampler()
    // Touched only on `queue`.
    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private var onStopped: (@Sendable (Error?) -> Void)?

    static var authorization: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Whether this build is allowed to use the microphone at all. The app is
    /// signed with the Hardened Runtime, under which macOS refuses microphone
    /// access — silently, without ever showing its permission dialog — unless
    /// the app carries the Audio Input entitlement.
    static var buildHasAudioInputEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return true }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.device.audio-input" as CFString, nil)
        return value as? Bool == true
    }

    /// Ask for microphone access (shows the system prompt the first time).
    static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Start capturing from the default input device. Returns its name.
    @discardableResult
    func start(onSamples: @escaping @Sendable ([Float]) -> Void,
               onStopped: @escaping @Sendable (Error?) -> Void) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            // Starting a capture session blocks for a moment, so do it off the main thread.
            queue.async {
                do {
                    continuation.resume(returning: try self.startOnQueue(onSamples: onSamples, onStopped: onStopped))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startOnQueue(onSamples: @escaping @Sendable ([Float]) -> Void,
                              onStopped: @escaping @Sendable (Error?) -> Void) throws -> String {
        stopOnQueue()
        guard let device = AVCaptureDevice.default(for: .audio) else { throw CaptureError.noDevice }

        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        // Ask for whisper's format directly; the resampler still converts if a
        // device delivers something else.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)

        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CaptureError.cannotUseDevice(device.localizedName)
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()

        resampler.onFirstFormat = { NSLog("Cue audio: microphone audio arriving (%@)", $0) }
        self.onSamples = onSamples
        self.onStopped = onStopped
        self.session = session

        // Report the capture dying underneath us: the device was unplugged, or
        // the session hit a runtime error.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.queue.async { self?.reportStopped(error) }
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
                self?.queue.async { self?.reportStopped(nil) }
            },
        ]

        session.startRunning()
        guard session.isRunning else {
            stopOnQueue()
            throw CaptureError.cannotUseDevice(device.localizedName)
        }
        return device.localizedName
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        onSamples = nil
        onStopped = nil
        session?.stopRunning()
        session = nil
    }

    private func reportStopped(_ error: Error?) {
        guard let callback = onStopped else { return }   // already stopped deliberately
        stopOnQueue()
        callback(error)
    }

    // MARK: AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let onSamples, let samples = resampler.convert(sampleBuffer) else { return }
        onSamples(samples)
    }
}

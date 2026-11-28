//
//  AppCore.swift
//  cluelyopen
//
//  App delegate: owns the menu-bar item and the floating overlay panel, and
//  wires the overlay to OpenCluelyCore — the AnswerEngine for answers and the
//  LiveTranscriber for Listen.
//

import AppKit
import SwiftUI
import Combine
import AVFoundation
import ScreenCaptureKit
import OpenCluelyCore

final class AppCore: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var overlay: OverlayBarWindow?
    private let model = AnswerModel()
    private let levels = AudioLevels()

    private lazy var settings = Settings(store: UserDefaults.standard, tier: RAMTier.detected())
    private lazy var modes = ModesManager(store: UserDefaults.standard)

    // Answers. Only one streams on screen at a time. A question from the user
    // replaces whatever is there; an automatic answer waits for the screen.
    private var askTask: Task<Void, Never>?
    private var askGeneration = 0
    /// The request whose answer is on screen (being fetched or streaming), if any.
    private var answering: AskRequest?
    /// Identifies the request started most recently, of either kind.
    private var latestAsk: AskTicket?
    /// Something to say on the status line once the screen is free and no
    /// answer is on its way (until then the line belongs to the answers).
    private var noticeAfterAnswer: String?

    // Auto-answer: answering the other side without being asked.
    private var autoTrigger = AutoAnswerTrigger()
    /// Automatic answers that have been asked for and aren't on screen yet,
    /// oldest first. Each comes onto the screen once the model has really begun
    /// to answer AND the screen is free.
    private var autoJobs: [AutoJob] = []
    /// How far into the conversation (a transcript mark) the automatic answers
    /// have got: what was said before this point has had its answer.
    private var answeredThrough = 0

    // Listen (audio → transcript).
    private let transcript = ConversationTranscript()
    /// The speech model, loaded once and kept between Listen sessions. Holding
    /// the load itself (not just its result) lets a session that starts while
    /// the model is still loading wait for that load instead of starting another.
    private var speechModel: (name: String, language: String, loading: Task<WhisperEngine, Error>)?
    private var listen: ListenSession?          // non-nil while listening
    private var winding: ListenSession?         // stopped, still transcribing its last audio
    private var isChangingListenState = false

    // Which provider the model menu's list belongs to, and when it was fetched.
    private var modelsProvider: Provider?
    private var modelsFetchedAt = Date.distantPast

    // Read Screen (OCR) wiring.
    private let screenReader = ScreenReader()

    // Settings window.
    private let settingsWindow = SettingsWindowController()

    // Onboarding.
    private let permissions = PermissionsManager()
    private let onboarding = OnboardingWindowController()

    // Launch splash.
    private let splash = SplashWindowController()

    // Global hotkeys.
    private var hotkeys: HotkeyManager?

    #if DEBUG
    private var selfTestObservers: Set<AnyCancellable> = []
    private var selfTestLog: ((String) -> Void)?
    #endif

    /// One request for an answer.
    private struct AskRequest {
        /// What the model is asked.
        var question: String
        var context: AnswerContext
        /// Shown in small print above the answer.
        var label = ""
        /// `question` is a canned instruction and the real question is in the
        /// context, so the model should work out the answer style.
        var inferStyle = false
        /// `question` was typed by the user; if it can't be answered, put it
        /// back in the input field instead of losing it.
        var restoreOnFailure = false
        var isRetry = false
        /// The answer is to something said in the conversation Listen heard
        /// (rather than to a question the user typed), so it becomes part of
        /// that conversation's record: later answers build on it.
        var answersConversation = false
        /// Asked for automatically, when the other side stopped talking.
        var isAuto = false
        /// Where the conversation stood when this was asked (a transcript
        /// mark) — which is where its answer belongs in the record.
        var asked = 0

        /// The question as shown above the answer. An automatic answer has
        /// none: what it answers is right there in the transcript.
        var shownQuestion: String { isAuto ? "" : question }
    }

    /// An automatic answer on its way to the screen.
    private final class AutoJob {
        let request: AskRequest
        var task: Task<Void, Never>?
        init(_ request: AskRequest) { self.request = request }
    }

    private final class AskTicket {}

    /// Everything that lives for one press of the Listen button. Each session
    /// has its own capture objects, so a start or stop that finishes late can
    /// only ever affect the session it belongs to.
    private final class ListenSession {
        let transcriber: LiveTranscriber
        let chunks: AsyncStream<AudioChunk>.Continuation
        let systemAudio = SystemAudioCapture()
        let microphone = MicrophoneCapture()
        var pump: Task<Void, Never>?
        var events: Task<Void, Never>?
        var clock: Task<Void, Never>?
        /// Self-test only: a recording being played in as the meeting audio.
        var playback: Task<Void, Never>?
        var speechModelReady = false
        var microphoneRestarts = 0
        var microphoneStartedAt = Date.distantPast
        /// Set when the conversation this session belongs to has been ended:
        /// anything it still reports is no longer wanted.
        var discardEvents = false

        init(transcriber: LiveTranscriber, chunks: AsyncStream<AudioChunk>.Continuation) {
            self.transcriber = transcriber
            self.chunks = chunks
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar app, no dock icon
        #if DEBUG
        if runSelfTestIfRequested() { return }
        #endif
        // Play the brand splash first, then bring up the app.
        splash.show { [weak self] in
            self?.beginSession()
        }
    }

    /// Runs after the splash fades: menu bar, hotkeys, then either the first-run
    /// tour (before showing the bar) or the overlay directly.
    private func beginSession() {
        setupStatusItem()
        startHotkeys()

        if onboarding.shouldShow {
            // Show the wizard first; reveal the overlay only once it's dismissed.
            // A brief delay lets the just-closed splash window release the
            // activation state so the onboarding window reliably comes to front.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.onboarding.show(permissions: self.permissions) { [weak self] in
                    self?.showOverlay()
                    self?.overlay?.orderFrontRegardless()
                }
            }
        } else {
            showOverlay()
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Aperture-eye mark, template-rendered so it adapts to light/dark menu bars.
        let symbol = NSImage(systemSymbolName: "eye", accessibilityDescription: "Cue")
        symbol?.isTemplate = true
        item.button?.image = symbol
        item.button?.toolTip = "Cue"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle Overlay", action: #selector(toggleOverlay), keyEquivalent: "\\"))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Setup Guide…", action: #selector(showOnboarding), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Cue",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    @objc private func openSettings() {
        settingsWindow.show(settings: settings, modes: modes, permissions: permissions,
                            whisperModels: WhisperEngine.bundledModels(),
                            onChange: { [weak self] in
                                self?.refreshModels()
                                self?.autoAnswerSettingChanged()
                            })
    }

    @objc private func showOnboarding() {
        onboarding.show(permissions: permissions) { [weak self] in
            self?.overlay?.orderFrontRegardless()
        }
    }

    // MARK: - Overlay

    private func showOverlay() {
        let view = OverlayBarView(
            model: model,
            levels: levels,
            onSubmit: { [weak self] q in self?.askUsingCurrentContext(q) },
            onToggleListen: { [weak self] in self?.toggleListen() },
            onToggleAutoAnswer: { [weak self] in self?.toggleAutoAnswer() },
            onToggleInvisible: { [weak self] in self?.toggleInvisible() },
            onReadScreen: { [weak self] in self?.readScreen() },
            onScreenshot: { [weak self] in self?.captureScreenshot() },
            onUploadFile: { [weak self] in self?.uploadFile() },
            onSelectModel: { [weak self] name in self?.selectModel(name) },
            onRefreshModels: { [weak self] in self?.refreshModels() },
            onEndSession: { [weak self] in self?.endSession() },
            onOpenSettings: { [weak self] in self?.openSettings() }
        )
        let host = NSHostingView(rootView: view)
        // No `.preferredContentSize` here: the user's dragged window size is the
        // source of truth, and the SwiftUI view fills whatever size it's given.
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        let panel = OverlayBarWindow(content: host)
        panel.setClampedContentSize(settings.overlaySize)
        panel.setFrameOrigin(settings.overlayOrigin)
        // Persist whatever size the user drags the bar to.
        panel.onResize = { [weak self] size in self?.settings.overlaySize = size }
        panel.onBecomeKey = { [weak self] in self?.refreshModelsIfStale() }
        panel.orderFrontRegardless()
        overlay = panel

        model.autoAnswer = settings.autoAnswer
        refreshModels()
    }

    // MARK: - Models

    /// Ask the ACTIVE provider which models it has and show those in the model
    /// menu. A model name only means something to its own provider, so nothing
    /// here ever carries a name from one provider over to another.
    private func refreshModels() {
        let provider = settings.provider
        model.providerName = provider.displayName
        model.currentModel = settings.textModel
        modelsFetchedAt = Date()
        if modelsProvider != provider {
            // Never leave another provider's models on offer while this
            // provider's list is on its way.
            modelsProvider = nil
            model.availableModels = []
            model.modelsNote = "Loading \(provider.shortName)'s models…"
        }
        Task {
            do {
                let models = try await ModelCatalog.models(for: provider, apiKey: settings.apiKey(for: provider))
                guard settings.provider == provider else { return }   // switched while loading
                modelsProvider = provider
                model.availableModels = models.map(\.id)
                model.modelsNote = provider == .ollama && models.isEmpty
                    ? "No models installed — in Terminal: ollama pull qwen2.5-coder:7b" : ""
                // Locally, the saved model may simply not have been pulled; use
                // one that is installed so the app works out of the box. (Cloud
                // model names are never swapped automatically.)
                if provider == .ollama {
                    let saved = settings.textModel(for: .ollama)
                    let installed = ModelCatalog.resolve(saved: saved, in: models)
                    if installed != saved {
                        settings.setTextModel(installed, for: .ollama)
                        if model.status.isEmpty { model.status = "Using installed model \(installed)." }
                    }
                }
            } catch {
                guard settings.provider == provider else { return }
                modelsProvider = nil
                model.availableModels = []
                model.modelsNote = ErrorPresenter.message(for: error, provider: provider, model: settings.textModel)
            }
            model.currentModel = settings.textModel
        }
    }

    /// Refresh the model menu when the user returns to the overlay after a
    /// while — e.g. Ollama was started, or a model pulled, since the last look.
    private func refreshModelsIfStale() {
        if Date().timeIntervalSince(modelsFetchedAt) > 20 { refreshModels() }
    }

    private func selectModel(_ name: String) {
        // The list on show must belong to the provider in use; otherwise a name
        // from one provider would be saved as another's model.
        guard modelsProvider == settings.provider else {
            refreshModels()
            return
        }
        settings.textModel = name
        model.currentModel = name
        model.status = "Model set to \(name)."
    }

    /// Make sure there is a model that can read images. Cloud chat models all
    /// can; locally one has to be installed. Returns false (with an explanation
    /// in the status line) when there is none.
    private func prepareVisionModel() async -> Bool {
        guard settings.provider == .ollama else { return true }
        do {
            let models = try await ModelCatalog.models(for: .ollama, apiKey: "")
            guard models.contains(where: \.supportsVision) else {
                model.startSessionIfNeeded()
                model.status = "No local model that can read images. In Terminal: ollama pull llava — or switch to a cloud provider in Settings ▸ Provider."
                return false
            }
            // The provider may have been changed while the list was loading.
            guard settings.provider == .ollama else { return true }
            let saved = settings.visionModel(for: .ollama)
            let usable = ModelCatalog.resolve(saved: saved, in: models, needsVision: true)
            if usable != saved { settings.setVisionModel(usable, for: .ollama) }
            return true
        } catch {
            model.startSessionIfNeeded()
            model.status = ErrorPresenter.message(for: error, provider: .ollama, model: settings.visionModel)
            return false
        }
    }

    // MARK: - Global hotkeys

    private func startHotkeys() {
        let h = HotkeyManager(handlers: .init(
            toggleOverlay: { [weak self] in self?.toggleOverlay() },
            answer: { [weak self] in self?.answerFromHotkey() },
            move: { [weak self] dx, dy in self?.moveOverlay(dx: dx, dy: dy) },
            isOverlayVisible: { [weak self] in self?.overlay?.isVisible ?? false }
        ))
        h.start()
        hotkeys = h
        NSLog("Cue hotkeys started. Accessibility granted = %@",
              permissions.hasAccessibility ? "YES" : "NO (global shortcuts won't fire — grant it in System Settings)")
    }

    /// ⌘↩ from anywhere: send what is typed; otherwise answer the latest
    /// question in the conversation that Listen has heard.
    private func answerFromHotkey() {
        let typed = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            model.draft = ""
            askUsingCurrentContext(typed)
        } else if let conversation = conversationContext() {
            // What was said so far is being answered now, by hand: automatic
            // answers still on their way would only say it twice.
            autoTrigger.markAnswered()
            cancelAutoJobs()
            answeredThrough = transcript.mark
            ask("Answer the most recent question in the conversation.",
                context: .transcript(conversation), label: "From the conversation", inferStyle: true,
                answersConversation: true)
        } else {
            model.startSessionIfNeeded()
            model.collapsed = false
            model.status = model.listening
                ? "Nothing has been said yet — I'll answer once someone asks something."
                : "Nothing to answer yet. Type a question, or press the waveform button to listen."
        }
    }

    private func moveOverlay(dx: CGFloat, dy: CGFloat) {
        guard let overlay else { return }
        var origin = overlay.frame.origin
        origin.x += dx
        origin.y += dy
        overlay.setFrameOrigin(origin)
        settings.overlayOrigin = origin
    }

    @objc private func toggleOverlay() {
        guard let overlay else { return }
        if overlay.isVisible {
            overlay.orderOut(nil)
        } else {
            overlay.orderFrontRegardless()
            refreshModelsIfStale()
        }
    }

    /// Toggle whether the overlay is hidden from screen-share / recording.
    private func toggleInvisible() {
        guard let overlay else { return }
        let nowInvisible = overlay.toggleCaptureExclusion()
        model.invisible = nowInvisible
        model.status = nowInvisible
            ? "Invisible mode ON — hidden from screen-share (not from ScreenCaptureKit recorders on macOS 15+)."
            : "Visible mode — everyone can see this window."
    }

    // MARK: - Session

    /// End the session at once: what is on screen is archived, and a question
    /// asked a moment later starts a clean new session.
    private func endSession() {
        // Stop the answer in flight, keeping what it had produced so far.
        askTask?.cancel()
        askGeneration += 1
        answering = nil
        noticeAfterAnswer = nil
        cancelAutoJobs()
        answeredThrough = 0
        autoTrigger.markAnswered()
        if !model.answer.isEmpty {
            model.addExchange(query: model.query, answer: model.answer, contextLabel: model.contextLabel)
        }
        // Phrases still being spoken are archived as they stand; audio that
        // hasn't been transcribed yet is let go rather than waited for.
        for (speaker, live) in [(Speaker.them, model.liveThem), (.me, model.liveMe)] where !live.isEmpty {
            model.appendUtterance(live, speaker: speaker)
        }
        winding?.discardEvents = true
        if let session = detachListenSession() {
            session.discardEvents = true
            Task { await tearDown(session, keepPending: false) }
        }
        transcript.clear()
        model.endSession()
    }

    // MARK: - Listen (audio → transcript)

    private func toggleListen() {
        // Starting and stopping both take a moment; ignore clicks meanwhile.
        guard !isChangingListenState else { return }
        isChangingListenState = true
        Task {
            if listen == nil {
                await startListening()
            } else {
                model.status = "Finishing the transcript…"
                await stopListening()
                if model.sessionActive {   // not ended in the meantime
                    model.status = transcript.isEmpty
                        ? "Stopped listening — nothing was said."
                        : "Stopped listening. Press ⌘↩ to answer the last question."
                }
            }
            isChangingListenState = false
        }
    }

    private func startListening() async {
        guard listen == nil else { return }
        model.startSessionIfNeeded()
        model.collapsed = false
        model.showHistory = false

        // The speech model: reuse the loaded one unless the setting changed.
        let bundled = WhisperEngine.bundledModels()
        let name = bundled.contains(settings.whisperModel) ? settings.whisperModel : (bundled.first ?? "")
        guard let modelURL = WhisperEngine.modelURL(named: name) else {
            model.status = "No speech model is bundled with the app. Download ggml-base.en.bin into cluelyopen/cluelyopen/ (see the README) and build again."
            return
        }
        let language = settings.speechLanguage
        let loading: Task<WhisperEngine, Error>
        if let speechModel, speechModel.name == name, speechModel.language == language {
            loading = speechModel.loading
        } else {
            loading = Task { try await WhisperEngine.load(modelURL: modelURL, name: name, language: language) }
            speechModel = (name, language, loading)
        }

        // Audio that arrives while the model is still loading simply waits here.
        let transcriber = LiveTranscriber { samples, isFinal in
            guard let engine = try? await loading.value else { return "" }
            return await engine.transcribe(samples, isFinal: isFinal)
        }
        let (stream, chunks) = AsyncStream<AudioChunk>.makeStream()
        let session = ListenSession(transcriber: transcriber, chunks: chunks)
        listen = session
        levels.reset()
        model.listening = true
        updateListenStatus()

        session.pump = Task { [weak self] in
            for await chunk in stream {
                self?.levels.record(chunk)
                await transcriber.append(chunk.samples, speaker: chunk.speaker, at: chunk.time)
            }
        }
        session.events = Task { [weak self] in
            for await event in transcriber.events where !session.discardEvents {
                self?.handle(event)
            }
        }
        // A source that falls silent can't signal the end of a phrase by
        // itself, so the transcriber is told the time a few times a second.
        session.clock = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                await transcriber.tick(at: ProcessInfo.processInfo.systemUptime)
            }
        }
        Task { [weak self] in
            do {
                _ = try await loading.value
                guard let self, self.listen === session else { return }
                session.speechModelReady = true
                self.updateListenStatus()
            } catch {
                guard let self else { return }
                // Forget the failed load so the next Listen tries afresh.
                if self.speechModel?.loading == loading { self.speechModel = nil }
                guard self.listen === session else { return }
                await self.stopListening()
                self.model.status = "Couldn't load the speech model: \(error.localizedDescription)"
            }
        }

        // The two sources start independently: one being unavailable must not
        // stop the other. Neither is waited for — the microphone may sit behind
        // a permission prompt and macOS can take its time handing over the
        // meeting audio — so the Listen button stays responsive throughout.
        Task { [weak self] in await self?.startMicrophone(for: session) }
        // Answers are about to be asked for without warning: have a local
        // model in memory by then, rather than loading it on the first one.
        if settings.autoAnswer, settings.provider == .ollama {
            let localModel = settings.textModel(for: .ollama)
            Task.detached { await OllamaClient(baseURL: ModelCatalog.ollamaBaseURL).preload(model: localModel) }
        }
        #if DEBUG
        if let recording = UserDefaults.standard.object(forKey: "CueSelfTestAudio") as? String {
            playRecording(at: recording, into: session)
            return
        }
        #endif
        Task { [weak self] in await self?.startSystemAudio(for: session) }
    }

    /// Meeting audio — whatever the Mac is playing.
    ///
    /// With the permission in place a failure to start is normally temporary
    /// (macOS offers no display to capture from while the screen is locked or
    /// asleep, or its capture service is restarting), so this keeps trying for
    /// as long as the Listen session lasts rather than giving up.
    private func startSystemAudio(for session: ListenSession, attempt: Int = 0) async {
        guard listen === session else { return }
        if attempt == 0 { levels.systemState = .starting }
        let chunks = session.chunks
        do {
            try await session.systemAudio.start(
                onSamples: { samples in
                    chunks.yield(AudioChunk(samples: samples, speaker: .them,
                                            time: ProcessInfo.processInfo.systemUptime))
                },
                onStopped: { [weak self] error in
                    Task { @MainActor in self?.systemAudioStopped(session, error) }
                })
            guard listen === session else {
                await session.systemAudio.stop()
                return
            }
            levels.systemState = .on
        } catch {
            guard listen === session else { return }
            if !permissions.hasScreenRecording {
                levels.systemState = .unavailable("needs the Screen Recording permission (Settings ▸ Permissions)")
            } else {
                levels.systemState = .retrying("isn't available yet (\(error.localizedDescription)) — still trying")
                Task { [weak self] in
                    // Quick retries at first, then a gentle pace for as long as
                    // the session lasts (the check itself is cheap).
                    try? await Task.sleep(nanoseconds: attempt < 10 ? 1_000_000_000 : 5_000_000_000)
                    guard let self, self.listen === session else { return }
                    await self.startSystemAudio(for: session, attempt: attempt + 1)
                }
            }
        }
        updateListenStatus()
    }

    /// The user's own voice.
    private func startMicrophone(for session: ListenSession) async {
        guard listen === session else { return }
        guard settings.captureMicrophone else {
            levels.microphoneState = .off
            return
        }
        levels.microphoneState = .starting
        switch MicrophoneCapture.authorization {
        case .authorized:
            break
        case .notDetermined:
            updateListenStatus()
            let granted = await MicrophoneCapture.requestAccess()
            guard listen === session else { return }
            guard granted else { return microphoneUnavailable(session, Self.microphoneRefusalReason(asked: true)) }
        default:
            return microphoneUnavailable(session, Self.microphoneRefusalReason(asked: false))
        }

        let chunks = session.chunks
        do {
            let device = try await session.microphone.start(
                onSamples: { samples in
                    chunks.yield(AudioChunk(samples: samples, speaker: .me,
                                            time: ProcessInfo.processInfo.systemUptime))
                },
                onStopped: { [weak self] error in
                    Task { @MainActor in self?.microphoneStopped(session, error) }
                })
            guard listen === session else {
                session.microphone.stop()
                return
            }
            NSLog("Cue audio: microphone is “%@”", device)
            session.microphoneStartedAt = Date()
            levels.microphoneState = .on
            updateListenStatus()
        } catch {
            microphoneUnavailable(session, error.localizedDescription)
        }
    }

    /// Why the microphone can't be used. A build without the Audio Input
    /// entitlement is refused by macOS without any dialog, which would
    /// otherwise look like the user had said no.
    private static func microphoneRefusalReason(asked: Bool) -> String {
        if !MicrophoneCapture.buildHasAudioInputEntitlement {
            return "can't be used by this build: enable Audio Input under Signing & Capabilities ▸ Hardened Runtime in Xcode, then build again"
        }
        return asked ? "access was not allowed (Settings ▸ Permissions)"
                     : "access is turned off for Cue (Settings ▸ Permissions)"
    }

    private func microphoneUnavailable(_ session: ListenSession, _ reason: String) {
        guard listen === session else { return }
        levels.microphoneState = .unavailable(reason)
        updateListenStatus()
    }

    /// Meeting-audio capture ended on its own. If the user ended it from the
    /// menu bar's recording indicator that choice is respected; anything else
    /// (the display slept, the capture service restarted) is restarted.
    private func systemAudioStopped(_ session: ListenSession, _ error: Error?) {
        guard listen === session else { return }
        levels.system = 0
        if let error = error as? SCStreamError, error.code == .userStopped {
            levels.systemState = .unavailable("was stopped from the menu bar — press the waveform button twice to listen again")
            updateListenStatus()
            return
        }
        levels.systemState = .retrying("was interrupted — restarting")
        updateListenStatus()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.listen === session else { return }
            await self.startSystemAudio(for: session, attempt: 1)
        }
    }

    /// The microphone went away (unplugged, AirPods disconnected…). Carry on
    /// with whatever the default input device is now.
    private func microphoneStopped(_ session: ListenSession, _ error: Error?) {
        guard listen === session else { return }
        levels.microphone = 0
        // Only repeated failures in quick succession count against it; a
        // device swapped now and then during a long meeting is normal.
        if Date().timeIntervalSince(session.microphoneStartedAt) > 30 { session.microphoneRestarts = 0 }
        guard session.microphoneRestarts < 3 else {
            return microphoneUnavailable(session, "the microphone stopped responding")
        }
        session.microphoneRestarts += 1
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)   // let macOS settle on the new default device
            await self?.startMicrophone(for: session)
        }
    }

    /// Describe, in the status line, what Listen is and isn't hearing.
    private func updateListenStatus() {
        guard let session = listen else { return }
        let system = levels.systemState
        let microphone = levels.microphoneState

        var notes: [String] = []
        var systemGone = false, microphoneGone = microphone == .off
        switch system {
        case .unavailable(let reason): notes.append("Meeting audio \(reason)."); systemGone = true
        case .retrying(let reason): notes.append("Meeting audio \(reason).")
        default: break
        }
        if case .unavailable(let reason) = microphone {
            notes.append("Microphone \(reason).")
            microphoneGone = true
        }
        let problems = notes.joined(separator: " ")

        // Neither source can work and nothing is going to change that: stop.
        if systemGone && microphoneGone {
            Task {
                await stopListening()
                model.status = "Can't listen. \(problems)"
            }
            return
        }

        let hearing: String
        switch (system == .on, microphone == .on) {
        case (true, true): hearing = "Listening to the meeting and your microphone."
        case (true, false): hearing = microphoneGone && microphone != .off ? "Listening to the meeting only." : "Listening to the meeting."
        case (false, true): hearing = "Listening to your microphone only."
        case (false, false):
            model.status = problems.isEmpty ? "Starting to listen…" : problems
            return
        }

        if !session.speechModelReady {
            model.status = "Loading the speech model…"
        } else if microphone == .starting, MicrophoneCapture.authorization == .notDetermined {
            model.status = hearing + " Allow microphone access in the dialog to include your own voice."
        } else if problems.isEmpty {
            model.status = hearing + (settings.autoAnswer && system == .on
                ? " An answer appears when they stop talking — or press ⌘↩."
                : " Press ⌘↩ for an answer.")
        } else {
            model.status = hearing + " " + problems
        }
    }

    /// Stop listening, letting what was already captured flow into the
    /// transcript first — the last words spoken are usually the ones that matter.
    private func stopListening() async {
        guard let session = detachListenSession() else { return }
        winding = session
        // No speech model yet means nothing has been transcribed; waiting for it
        // to load just to finish a few seconds of audio would leave the button dead.
        await tearDown(session, keepPending: session.speechModelReady)
        if winding === session { winding = nil }
        if listen == nil {
            model.liveThem = ""
            model.liveMe = ""
        }
    }

    /// Take the current Listen session off the UI, immediately.
    private func detachListenSession() -> ListenSession? {
        guard let session = listen else { return nil }
        listen = nil
        model.listening = false
        levels.reset()
        return session
    }

    /// Stop a detached session's captures and its transcriber.
    /// - Parameter keepPending: Recognise audio that was captured but not yet
    ///   transcribed (`true`), or abandon it.
    private func tearDown(_ session: ListenSession, keepPending: Bool) async {
        session.clock?.cancel()
        session.playback?.cancel()
        session.microphone.stop()
        await session.systemAudio.stop()
        session.chunks.finish()
        await session.pump?.value
        if keepPending {
            await session.transcriber.finish()
        } else {
            await session.transcriber.cancel()
        }
        await session.events?.value
    }

    private func handle(_ event: LiveTranscriber.Event) {
        switch event {
        case .partial(.them, let text):
            model.liveThem = text
        case .partial(.me, let text):
            model.liveMe = text
        case .final(let speaker, let text):
            transcript.append(text, speaker: speaker)
            model.appendUtterance(text, speaker: speaker)
            if speaker == .them { autoTrigger.heard(text) }
        case .turnEnded(.them):
            theyStoppedTalking()
        case .turnEnded(.me):
            break
        }
    }

    // MARK: - Auto-answer

    private static let thinking = "Thinking…"
    private static let nothingToAnswerHint = "Nothing to answer in what they just said — ⌘↩ answers anyway."

    /// The other side has stopped talking. With Auto-answer on, that is the
    /// cue to ask for an answer — no keypress needed.
    private func theyStoppedTalking() {
        guard settings.autoAnswer, listen != nil else { return }
        if autoTrigger.turnEnded() { autoAnswer() }
    }

    /// Ask about what is new in the conversation: everything said since the
    /// last automatic request that got an answer or is still on its way. (What
    /// a request found nothing to answer in, or failed on, is thereby asked
    /// about again, together with what they have said since.)
    private func autoAnswer() {
        let asked = transcript.mark
        let from = max(answeredThrough, autoJobs.last?.request.asked ?? 0)
        guard settings.autoAnswer, from < asked,
              let conversation = conversationContext(unansweredFrom: from) else { return }
        note("auto-answer: they stopped talking — asking")
        start(AskRequest(question: AutoAnswer.request, context: .transcript(conversation), label: "Auto-answer",
                         inferStyle: true, answersConversation: true, isAuto: true, asked: asked))
    }

    /// The model looked at what they said and found nothing that needs an
    /// answer. Nothing is added to the conversation; ⌘↩ still answers.
    private func autoJobFoundNothing(_ job: AutoJob) {
        autoJobs.removeAll { $0 === job }
        note("auto-answer: nothing to answer")
        restStatus(Self.nothingToAnswerHint)
    }

    /// Bring an automatic answer onto the (free) screen. Called from within
    /// its own task, which from now on is the one that owns the screen.
    /// - Parameter answered: False when it is only coming on to report that
    ///   it failed: what it was asked about then still needs an answer.
    private func show(_ job: AutoJob, answered: Bool = true) -> Int {
        autoJobs.removeAll { $0 === job }
        if answered { answeredThrough = max(answeredThrough, job.request.asked) }
        let generation = present(job.request)
        askTask = job.task
        return generation
    }

    private func cancelAutoJobs() {
        for job in autoJobs { job.task?.cancel() }
        autoJobs.removeAll()
    }

    /// Set the status line now that an answer has ended or come to nothing:
    /// another is on its way, or there is something that was held back for
    /// this moment, or else `quiet`.
    private func restStatus(_ quiet: String = "") {
        guard answering == nil else { return }
        if !autoJobs.isEmpty {
            model.status = Self.thinking
        } else {
            model.status = noticeAfterAnswer ?? quiet
            noticeAfterAnswer = nil
        }
    }

    /// Whether the status line is only saying that an answer is being waited for.
    private var statusIsWaiting: Bool {
        model.status == Self.thinking || model.status.hasPrefix("Still w")
    }

    private func toggleAutoAnswer() {
        settings.autoAnswer.toggle()
        autoAnswerSettingChanged()
        model.startSessionIfNeeded()
        model.status = settings.autoAnswer
            ? "Auto-answer on — while listening, an answer appears as soon as they stop talking."
            : "Auto-answer off — press ⌘↩ when you want an answer."
    }

    /// Follow the Auto-answer setting (changed on the toolbar or in Settings).
    private func autoAnswerSettingChanged() {
        let wasOn = model.autoAnswer
        model.autoAnswer = settings.autoAnswer
        guard wasOn != settings.autoAnswer else { return }
        autoTrigger.markAnswered()
        if settings.autoAnswer {
            // From here on: what was said while it was off isn't answered after the fact.
            answeredThrough = transcript.mark
        } else {
            // Answers that haven't appeared yet are no longer wanted. One that
            // is already on screen is left to finish.
            cancelAutoJobs()
            if answering == nil, statusIsWaiting { model.status = "" }
        }
    }

    /// A line for the system log — and, during a self-test, for its log file.
    private func note(_ message: String) {
        NSLog("Cue %@", message)
        #if DEBUG
        selfTestLog?(message)
        #endif
    }

    /// The conversation heard this session — including what is being said at
    /// this very moment — as context for an answer. Nil if nothing was heard.
    /// - Parameter unansweredFrom: A transcript mark; the part of the
    ///   conversation from there on is marked as still to be answered.
    private func conversationContext(unansweredFrom: Int? = nil) -> String? {
        var text = transcript.formatted(maxChars: 4000, unansweredFrom: unansweredFrom)
        for (speaker, live) in [(Speaker.them, model.liveThem), (.me, model.liveMe)] where !live.isEmpty {
            text += (text.isEmpty ? "" : "\n") + "\(speaker.label): \(live)"
        }
        return text.isEmpty ? nil : text
    }

    // MARK: - Read Screen (OCR)

    private func readScreen() {
        model.startSessionIfNeeded()
        model.collapsed = false
        model.status = "Reading screen…"
        Task {
            do {
                let text = try await screenReader.readScreen()
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    model.status = "Nothing readable found on screen."
                    return
                }
                ask("Answer or solve the question shown on my screen.",
                    context: .screen(String(trimmed.prefix(8000))), label: "Read from screen", inferStyle: true)
            } catch {
                model.status = permissions.hasScreenRecording
                    ? "Couldn't read the screen: \(error.localizedDescription)"
                    : "Reading the screen needs the Screen Recording permission (Settings ▸ Permissions)."
            }
        }
    }

    // MARK: - Region Screenshot (→ vision model)

    private func captureScreenshot() {
        Task {
            // Show the crosshair FIRST so capture always feels responsive.
            model.startSessionIfNeeded()
            model.status = "Select a region…"
            guard let png = await ScreenshotCapture.captureRegion() else {
                model.status = "Screenshot canceled."
                return
            }
            guard await prepareVisionModel() else { return }
            ask("Solve or answer the problem shown in this image.",
                context: .image(ImagePreparer.prepare(png)), label: "From screenshot", inferStyle: true)
        }
    }

    // MARK: - File upload (→ context)

    private func uploadFile() {
        guard let file = FileImport.pickFile() else { return }
        model.startSessionIfNeeded()
        switch file {
        case .image(let data, let name):
            Task {
                guard await prepareVisionModel() else { return }
                ask("Answer or solve the problem in this image.", context: .image(data),
                    label: "File: \(name)", inferStyle: true)
            }
        case .text(let text, let name):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                model.status = "No readable text in \(name)."
                return
            }
            // Cap very large files so we don't overflow the prompt.
            let capped = String(trimmed.prefix(8000))
            ask("Use this file as context and answer the current question or summarize it.",
                context: .text(capped), label: "File: \(name)", inferStyle: true)
        }
    }

    // MARK: - Ask

    /// A typed question. If Listen has heard a conversation this session, it
    /// goes along as context.
    private func askUsingCurrentContext(_ q: String) {
        if let conversation = conversationContext() {
            ask(q, context: .transcript(conversation), label: "With the conversation", restoreOnFailure: true)
        } else {
            ask(q, context: .none, restoreOnFailure: true)
        }
    }

    private func ask(_ question: String, context: AnswerContext, label: String = "",
                     inferStyle: Bool = false, restoreOnFailure: Bool = false, answersConversation: Bool = false) {
        start(AskRequest(question: question, context: context, label: label, inferStyle: inferStyle,
                         restoreOnFailure: restoreOnFailure, answersConversation: answersConversation,
                         asked: transcript.mark))
    }

    /// Put `request` on screen as the answer now being given. Returns the
    /// generation that identifies it.
    ///
    /// If an answer is still streaming there, it stops here, and what it had
    /// produced so far is kept — in the log and in the conversation's record.
    /// Only a question from the user does that: an automatic answer waits
    /// until the screen is free (see `start`).
    private func present(_ request: AskRequest) -> Int {
        askTask?.cancel()
        askGeneration += 1
        if !model.answer.isEmpty {
            model.addExchange(query: model.query, answer: model.answer, contextLabel: model.contextLabel)
            if let cut = answering, cut.answersConversation { transcript.appendAnswer(model.answer, at: cut.asked) }
        }
        answering = request

        model.startSessionIfNeeded()
        model.query = request.shownQuestion
        model.answer = ""
        model.contextLabel = request.label
        model.status = Self.thinking
        if !request.isAuto {
            // An automatic answer arrives uninvited, so it leaves these alone:
            // it doesn't reopen a box the user has collapsed, pull them out of
            // History, or bring back an overlay they have hidden.
            model.collapsed = false
            model.showHistory = false
            overlay?.orderFrontRegardless()
        }
        return askGeneration
    }

    /// Ask the model.
    ///
    /// A question from the user goes on screen at once. An automatic answer
    /// is fetched in the background and comes on screen only when the model
    /// has really begun to answer — it may well find there is nothing to
    /// answer — and the screen is free. So nothing the user is reading is ever
    /// cut short or replaced by an answer they didn't ask for; if several are
    /// on their way they are simply shown one after another.
    private func start(_ request: AskRequest) {
        let provider = settings.provider
        var job: AutoJob?
        let presented: Int?
        if request.isAuto {
            let newJob = AutoJob(request)
            autoJobs.append(newJob)
            job = newJob
            presented = nil
            if answering == nil { model.status = Self.thinking }
        } else {
            noticeAfterAnswer = nil
            presented = present(request)
        }

        var usesVision = false
        if case .image = request.context { usesVision = true }
        let modelName = usesVision ? settings.visionModel : settings.textModel
        NSLog("Cue ask: provider=%@ model=%@ auto=%@", provider.rawValue, modelName, request.isAuto ? "yes" : "no")

        // Built fresh each time, so a provider, key or model changed a moment
        // ago in Settings is always the one used.
        var client = LLMClientFactory.make(for: settings)
        #if DEBUG
        // Self-test: `-CueSelfTestServer http://127.0.0.1:PORT` sends requests
        // to a scripted stand-in for the provider instead.
        if let server = (UserDefaults.standard.object(forKey: "CueSelfTestServer") as? String).flatMap(URL.init(string:)) {
            client = provider == .ollama ? OllamaClient(baseURL: server)
                                         : GeminiClient(apiKey: "self-test", baseURL: server)
        }
        #endif
        let engine = AnswerEngine(client: client, modes: modes, settings: settings)
        let stream = engine.answer(userText: request.question, context: request.context,
                                   inferStyleFromContext: request.inferStyle)
        let ticket = AskTicket()
        latestAsk = ticket
        let asked = Date()

        // A local model can take a while to load into memory; say so rather
        // than sit on "Thinking…" looking stuck.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.latestAsk === ticket, self.model.status == Self.thinking else { return }
            self.model.status = provider == .ollama
                ? "Still working — a local model can take a minute to load the first time…"
                : "Still waiting for \(provider.shortName)…"
        }

        let task = Task { [weak self] in
            // Nil while this is an automatic answer that isn't on screen yet.
            var generation = presented
            var failure: Error?
            // Local reasoning models sometimes write their deliberation into
            // the answer; the filter keeps only the answer itself.
            var reasoning = ReasoningFilter()
            var text = ""
            do {
                for try await token in stream {
                    guard let self, !Task.isCancelled else { return }
                    text = provider == .ollama ? reasoning.append(token) : text + token
                    if generation == nil, let job {
                        switch AutoAnswer.verdict(on: text) {
                        case .undecided:
                            continue
                        case .nothingToAnswer:
                            self.autoJobFoundNothing(job)
                            // Cancelling this task makes the loop's next step
                            // stop the request instead of reading on.
                            withUnsafeCurrentTask { $0?.cancel() }
                            continue
                        case .answer:
                            // Wait for the screen; what arrives meanwhile is kept.
                            guard self.answering == nil else { continue }
                            generation = self.show(job)
                            self.note(String(format: "auto-answer: on screen %.1f s after asking",
                                             Date().timeIntervalSince(asked)))
                        }
                    }
                    guard self.askGeneration == generation else { return }
                    // (A model shown its earlier answers as "Cue: …" may label this one too.)
                    let shown = request.answersConversation ? AutoAnswer.withoutLabel(text) : text
                    if self.model.answer.isEmpty, !shown.isEmpty {
                        self.model.status = ""
                    } else if shown.isEmpty, !self.model.answer.isEmpty {
                        // What had been shown turned out to be reasoning and was
                        // withdrawn; the answer proper is still to come.
                        self.model.status = Self.thinking
                    }
                    self.model.answer = shown
                }
            } catch {
                failure = error
            }
            // Replaced by the user's question, switched off, or the session
            // ended: whatever did that owns the UI now.
            guard let self, !Task.isCancelled else { return }

            if generation == nil, let job {
                // An automatic answer whose reply ended before it came on screen.
                let verdict = AutoAnswer.verdict(on: text, isComplete: true)
                if failure == nil, verdict == .nothingToAnswer {
                    self.autoJobFoundNothing(job)
                    return
                }
                if failure == nil, verdict == .answer {
                    // Complete, and waiting for the screen.
                    while self.answering != nil {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        guard !Task.isCancelled else { return }
                    }
                    generation = self.show(job)
                    self.note(String(format: "auto-answer: on screen %.1f s after asking",
                                     Date().timeIntervalSince(asked)))
                    self.model.status = ""
                    self.model.answer = AutoAnswer.withoutLabel(text)
                } else if self.answering != nil {
                    // It failed while another answer is on screen. That one is
                    // left alone; the user is told once the screen is free.
                    self.autoJobs.removeAll { $0 === job }
                    let problem = failure ?? LLMError.emptyResponse(reason: "it produced no answer text")
                    self.note("auto-answer failed: \(String(describing: problem))")
                    self.noticeAfterAnswer = "No answer to what they said last — ⌘↩ tries again. "
                        + ErrorPresenter.message(for: problem, provider: provider, model: modelName)
                    return
                } else {
                    // Nothing else is on screen: report the failure like any
                    // other. What it was asked about still needs an answer.
                    generation = self.show(job, answered: false)
                }
            }
            guard self.askGeneration == generation else { return }

            // This model reasoned even though it was asked not to. Next time it
            // is left to think: Ollama then keeps the reasoning out of the reply.
            if reasoning.foundReasoning, !self.settings.localModelThinking {
                self.settings.rememberThinkingLeak(modelName)
            }

            var answer = self.model.answer
            // A reply that turned out to say "nothing to answer" after all —
            // after a preamble, or once a local model's leaked reasoning had
            // been taken out — is not an answer.
            let declined = request.isAuto && failure == nil && AutoAnswer.isDecline(answer)
            if declined { answer = "" }
            if !answer.isEmpty {
                // Commit the exchange to the session log (even a partial one),
                // and to the conversation's record, where it was asked for.
                self.model.addExchange(query: request.shownQuestion, answer: answer, contextLabel: request.label)
                if request.answersConversation { self.transcript.appendAnswer(answer, at: request.asked) }
            } else if failure == nil, !declined {
                // Finished without an error but with nothing to show (e.g. a
                // reasoning model that never got past its deliberation).
                failure = LLMError.emptyResponse(reason: "it produced no answer text")
            }
            self.model.query = ""
            self.model.answer = ""
            self.model.contextLabel = ""

            guard let failure else {
                self.answering = nil
                if declined { self.note("auto-answer: nothing to answer") }
                self.restStatus(declined ? Self.nothingToAnswerHint : "")
                return
            }

            self.note("ask failed: \(String(describing: failure))")
            // A local model that isn't installed (never pulled, or removed
            // since): switch to one that is and ask again, once. Until that is
            // settled this request keeps the screen.
            if (failure as? LLMError)?.unusableModel != nil, provider == .ollama, answer.isEmpty, !request.isRetry,
               let installed = try? await ModelCatalog.models(for: .ollama, apiKey: "") {
                // A newer question has taken the screen meanwhile: it is theirs.
                guard self.askGeneration == generation else { return }
                let usable = ModelCatalog.resolve(saved: modelName, in: installed, needsVision: usesVision)
                let stillWanted = self.settings.provider == .ollama && (!request.isAuto || self.settings.autoAnswer)
                if stillWanted, usable != modelName {
                    if usesVision {
                        self.settings.setVisionModel(usable, for: .ollama)
                    } else {
                        self.settings.setTextModel(usable, for: .ollama)
                    }
                    self.model.currentModel = self.settings.textModel
                    var retry = request
                    retry.isRetry = true
                    self.answering = nil
                    self.start(retry)
                    self.model.status = "“\(modelName)” isn't installed in Ollama — using \(usable)…"
                    return
                }
            }
            let message = ErrorPresenter.message(for: failure, provider: provider, model: modelName)
            self.answering = nil
            self.model.status = message
            // An automatic answer on its way will take the status line with
            // it when it arrives: say this again once the screen is free.
            if !self.autoJobs.isEmpty { self.noticeAfterAnswer = message }
            if answer.isEmpty, request.restoreOnFailure, self.model.draft.isEmpty { self.model.draft = request.question }
            // The model list may be stale (model removed, Ollama restarted…).
            self.refreshModels()
        }
        if let job {
            job.task = task
        } else {
            askTask = task
        }
    }
}

// MARK: - Self-test (debug builds only)

#if DEBUG
extension AppCore {
    /// A way to exercise the real app from a terminal, without clicking:
    ///
    ///     cluelyopen.app/Contents/MacOS/cluelyopen -CueSelfTest listen -CueSelfTestSeconds 25 -CueSelfTestLog /tmp/cue.log
    ///     cluelyopen.app/Contents/MacOS/cluelyopen -CueSelfTest ask -CueSelfTestQuestion "What is a hash map?" -CueSelfTestLog /tmp/cue.log
    ///
    /// `listen` runs the Listen feature for the given time (play or say
    /// something meanwhile); `ask` sends one question with the current
    /// settings. Everything the overlay would have shown is written to the log,
    /// then the app quits. Returns false when no self-test was requested.
    ///
    /// Adding `-CueSelfTestAudio recording.wav` to `listen` plays that file in
    /// as the meeting audio (instead of capturing the Mac's sound), which
    /// exercises everything from there on — transcription, noticing that they
    /// stopped talking, the automatic answer — without a call to listen to.
    /// `-CueSelfTestAskAt 6` also types `-CueSelfTestQuestion` that many
    /// seconds into it. `-CueSelfTestSnapshot overlay.png` saves a picture of
    /// the overlay as it stands at the end of any self-test.
    fileprivate func runSelfTestIfRequested() -> Bool {
        // Launch arguments of the form "-Name value" are readable as defaults.
        func argument(_ name: String) -> String? { UserDefaults.standard.object(forKey: name) as? String }
        guard let mode = argument("CueSelfTest") else { return false }
        let seconds = max(3, argument("CueSelfTestSeconds").flatMap(Double.init) ?? 20)
        let logURL = URL(fileURLWithPath: argument("CueSelfTestLog") ?? NSTemporaryDirectory() + "cue-selftest.log")
        try? Data().write(to: logURL)
        let started = Date()
        let log: (String) -> Void = { line in
            let stamp = String(format: "%6.1fs  ", Date().timeIntervalSince(started))
            guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
            handle.seekToEndOfFile()
            handle.write(Data((stamp + line + "\n").utf8))
            try? handle.close()
        }

        setupStatusItem()
        showOverlay()
        selfTestLog = log
        log("self-test \(mode): provider=\(settings.provider.rawValue) textModel=\(settings.textModel) " +
            "screenRecording=\(permissions.hasScreenRecording) microphone=\(permissions.hasMicrophone) " +
            "autoAnswer=\(settings.autoAnswer) speechModels=\(WhisperEngine.bundledModels())")

        model.$status.removeDuplicates().sink { if !$0.isEmpty { log("status: \($0)") } }.store(in: &selfTestObservers)
        model.$liveThem.removeDuplicates().sink { if !$0.isEmpty { log("  ~Them: \($0)") } }.store(in: &selfTestObservers)
        model.$liveMe.removeDuplicates().sink { if !$0.isEmpty { log("  ~Me: \($0)") } }.store(in: &selfTestObservers)
        levels.$systemState.removeDuplicates().sink { log("meeting audio: \($0)") }.store(in: &selfTestObservers)
        levels.$microphoneState.removeDuplicates().sink { log("microphone: \($0)") }.store(in: &selfTestObservers)
        // What is added to the session log: finished phrases and answers.
        var itemsLogged = 0
        var turnsLogged = ""
        model.$sessionItems.sink { items in
            guard let last = items.last else { return }
            switch last.kind {
            case .transcript(let turns):
                let text = turns.map { "\($0.speaker.label): \($0.text)" }.joined(separator: " | ")
                if text != turnsLogged { turnsLogged = text; log("  ✔\(turns.last.map { "\($0.speaker.label): \($0.text)" } ?? "")") }
            case .exchange(let query, let answer, let label):
                guard items.count != itemsLogged else { return }
                log("ANSWER [\(label.isEmpty ? "asked" : label)]\(query.isEmpty ? "" : " to “\(query)”"):\n\(answer)")
            }
            itemsLogged = items.count
        }.store(in: &selfTestObservers)
        model.$answer.map { !$0.isEmpty }.removeDuplicates().dropFirst()
            .sink { log($0 ? "answer: streaming…" : "answer: off screen") }.store(in: &selfTestObservers)

        // Loudest level seen per source in each second — shows audio is arriving.
        var peak: (system: Float, microphone: Float) = (0, 0)
        var chunks: (system: Int, microphone: Int) = (0, 0)     // audio deliveries, to show the cadence
        levels.$system.dropFirst().sink { peak.system = max(peak.system, $0); chunks.system += 1 }.store(in: &selfTestObservers)
        levels.$microphone.dropFirst().sink { peak.microphone = max(peak.microphone, $0); chunks.microphone += 1 }.store(in: &selfTestObservers)

        Task {
            switch mode {
            case "listen":
                toggleListen()
                if let askAt = argument("CueSelfTestAskAt").flatMap(Double.init) {
                    let question = argument("CueSelfTestQuestion") ?? "In one sentence, what is a hash map?"
                    Task {
                        try? await Task.sleep(nanoseconds: UInt64(askAt * 1_000_000_000))
                        log("typed: \(question)")
                        askUsingCurrentContext(question)
                    }
                }
                for _ in 0 ..< Int(seconds) {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    log(String(format: "levels: meeting %.2f  microphone %.2f   (audio deliveries this second: meeting %d, microphone %d)",
                               peak.system, peak.microphone, chunks.system, chunks.microphone))
                    peak = (0, 0)
                    chunks = (0, 0)
                }
                while isChangingListenState { try? await Task.sleep(nanoseconds: 100_000_000) }
                if listen != nil { toggleListen() }
                while isChangingListenState { try? await Task.sleep(nanoseconds: 100_000_000) }
                await answersToSettle()
                log("TRANSCRIPT:\n" + transcript.formatted(maxChars: 100_000))
            case "ask":
                let question = argument("CueSelfTestQuestion") ?? "In one sentence, what is a hash map?"
                log("question: \(question)")
                ask(question, context: .none, restoreOnFailure: true)
                await answersToSettle()
            case "toggle":
                // Stress the Listen lifecycle: on/off/on/off/on as fast as the app
                // accepts it, so starts and stops of successive sessions overlap.
                // The last "on" must be left listening, and stopping it must be clean.
                func settle() async { while isChangingListenState { try? await Task.sleep(nanoseconds: 10_000_000) } }
                for step in ["on", "off", "on", "off", "on"] {
                    toggleListen()
                    log("toggled \(step)")
                    await settle()
                }
                for _ in 0 ..< 5 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    log(String(format: "levels: meeting %.2f  microphone %.2f  listening=%@", peak.system, peak.microphone,
                               listen == nil ? "no" : "yes"))
                    peak = (0, 0)
                }
                toggleListen()
                await settle()
                log("stopped; listening=\(listen == nil ? "no" : "yes")")
            default:
                log("unknown self-test mode “\(mode)” (use listen, ask or toggle)")
            }
            if let path = argument("CueSelfTestSnapshot") { snapshotOverlay(to: path) }
            log("done")
            NSApp.terminate(nil)
        }
        return true
    }

    /// Save a picture of the overlay's contents (drawn off-screen, so it works
    /// with the display locked or asleep; translucent backgrounds come out plain).
    private func snapshotOverlay(to path: String) {
        guard let overlay, let view = overlay.contentView else { return }
        overlay.onResize = nil                              // a size for the picture, not one to remember
        overlay.setContentSize(NSSize(width: 660, height: 560))
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Wait for every answer in flight — including an automatic retry, and
    /// automatic answers still on their way to the screen.
    private func answersToSettle() async {
        var waitedFor = -1
        while waitedFor != askGeneration || !autoJobs.isEmpty {
            waitedFor = askGeneration
            for job in autoJobs { await job.task?.value }
            await askTask?.value
        }
    }

    /// Play a recording into `session` as its meeting audio, in real time and
    /// followed by silence — the way ScreenCaptureKit delivers a call.
    private func playRecording(at path: String, into session: ListenSession) {
        guard let samples = Self.loadRecording(path) else {
            note("self-test: can't read the recording at \(path)")
            return
        }
        note(String(format: "self-test: playing %.1f s of recorded audio as the meeting audio", Double(samples.count) / 16_000))
        levels.systemState = .on
        updateListenStatus()
        let chunks = session.chunks
        session.playback = Task.detached {
            let started = ProcessInfo.processInfo.systemUptime
            let size = 320                                   // 20 ms
            var index = 0
            while !Task.isCancelled {
                let due = started + Double(index + size) / 16_000
                let wait = due - ProcessInfo.processInfo.systemUptime
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                let end = min(index + size, samples.count)
                let slice = index < samples.count ? Array(samples[index ..< end]) : []
                chunks.yield(AudioChunk(samples: slice + [Float](repeating: 0, count: size - slice.count),
                                        speaker: .them, time: ProcessInfo.processInfo.systemUptime))
                index += size
            }
        }
    }

    /// Read an audio file as 16 kHz mono samples.
    private static func loadRecording(_ path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                           frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: input)) != nil,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target) else { return nil }
        converter.downmix = true
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, let channel = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}
#endif

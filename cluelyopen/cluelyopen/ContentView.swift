//
//  ContentView.swift
//  cluelyopen
//
//  The compact command-bar overlay view + its observable model.
//

import SwiftUI
import Combine
import OpenCluelyCore

/// One entry in a session's continuous log — either a Q&A exchange or a
/// stretch of transcribed conversation.
struct SessionItem: Identifiable {
    enum Kind {
        case exchange(query: String, answer: String, contextLabel: String)
        case transcript([TranscriptTurn])
    }
    let id: UUID
    var kind: Kind
    let time = Date()

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

/// A finished (archived) session, browsable from History.
struct ArchivedSession: Identifiable {
    let id = UUID()
    let startedAt: Date
    let endedAt: Date
    let items: [SessionItem]

    var title: String {
        let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"
        return f.string(from: startedAt)
    }
}

/// Holds the live overlay state, the CURRENT session's log, and archived sessions.
final class AnswerModel: ObservableObject {
    // Live streaming state (the in-progress answer).
    @Published var query: String = ""
    @Published var answer: String = ""
    @Published var status: String = ""
    @Published var contextLabel: String = ""

    /// What is typed in the input field. Lives here (not in the view) so the
    /// global ⌘↩ shortcut can send it too.
    @Published var draft: String = ""

    // Listen: what each side is saying right now (replaced as recognition
    // improves, then cleared when the phrase is committed to the session log).
    @Published var listening: Bool = false
    @Published var liveThem: String = ""
    @Published var liveMe: String = ""

    // Session state.
    @Published var sessionActive: Bool = false
    @Published var sessionItems: [SessionItem] = []   // current session's log
    @Published var archived: [ArchivedSession] = []   // past sessions (History)
    private var sessionStart = Date()
    private var nextTurnID = 0

    // Feature / UI state.
    @Published var invisible: Bool = false
    /// Whether Listen answers by itself when the other side stops talking.
    @Published var autoAnswer: Bool = false
    @Published var providerName: String = ""
    @Published var availableModels: [String] = []
    @Published var currentModel: String = ""
    /// Shown in the model menu when there is nothing to list (and why).
    @Published var modelsNote: String = ""
    @Published var collapsed: Bool = false
    @Published var showHistory: Bool = false

    /// True when there's anything to show in the current session's box.
    var hasConversation: Bool {
        sessionActive && (!sessionItems.isEmpty || !answer.isEmpty || !status.isEmpty
                          || listening || !liveThem.isEmpty || !liveMe.isEmpty)
    }

    var placeholder: String {
        if listening, autoAnswer { return "Ask about the conversation — answers appear by themselves" }
        if listening { return "Ask about the conversation, or ⌘↩ for Answer" }
        if !sessionItems.isEmpty { return "Ask follow-up" }
        return "Ask anything, or ⌘↩ for Answer"
    }

    // MARK: - Session lifecycle

    /// Called at the first action; a no-op if a session is already running.
    func startSessionIfNeeded() {
        guard !sessionActive else { return }
        sessionActive = true
        sessionStart = Date()
        sessionItems = []
        collapsed = false
        showHistory = false
    }

    /// Append a completed Q&A to the current session log.
    func addExchange(query: String, answer: String, contextLabel: String) {
        startSessionIfNeeded()
        sessionItems.append(SessionItem(kind: .exchange(query: query, answer: answer,
                                                        contextLabel: contextLabel)))
    }

    /// Append a finished phrase of the conversation. Consecutive phrases grow
    /// one transcript block (joining back-to-back phrases by the same speaker);
    /// a Q&A in between starts a new block, so the log stays in order.
    func appendUtterance(_ text: String, speaker: Speaker) {
        startSessionIfNeeded()
        if let last = sessionItems.indices.last, case .transcript(var turns) = sessionItems[last].kind {
            if let lastTurn = turns.indices.last, turns[lastTurn].speaker == speaker {
                turns[lastTurn].text += " " + text
            } else {
                turns.append(makeTurn(text, speaker))
            }
            sessionItems[last].kind = .transcript(turns)
        } else {
            sessionItems.append(SessionItem(kind: .transcript([makeTurn(text, speaker)])))
        }
    }

    private func makeTurn(_ text: String, _ speaker: Speaker) -> TranscriptTurn {
        nextTurnID += 1
        return TranscriptTurn(id: nextTurnID, speaker: speaker, text: text)
    }

    /// End the session: archive it, clear the live state, ready for a fresh one.
    func endSession() {
        if sessionActive && !sessionItems.isEmpty {
            archived.append(ArchivedSession(startedAt: sessionStart, endedAt: Date(),
                                            items: sessionItems))
        }
        sessionActive = false
        sessionItems = []
        query = ""; answer = ""; status = ""; contextLabel = ""
        liveThem = ""; liveMe = ""
        listening = false
    }
}

/// Live state of the two Listen sources, shown as small meters while listening
/// so it is obvious whether audio is actually arriving. Kept separate from
/// `AnswerModel` because it changes many times a second.
final class AudioLevels: ObservableObject {
    enum SourceState: Equatable {
        case off
        case starting
        case on
        /// Couldn't start yet, but still trying (reason shown as a tooltip) —
        /// e.g. macOS offers no display while the screen is locked.
        case retrying(String)
        /// Not capturing, with the reason (shown as a tooltip).
        case unavailable(String)
    }

    @Published var system: Float = 0
    @Published var microphone: Float = 0
    @Published var systemState: SourceState = .off
    @Published var microphoneState: SourceState = .off

    func record(_ chunk: AudioChunk) {
        let value = Self.meter(chunk.samples)
        switch chunk.speaker {
        case .them: system = value
        case .me: microphone = value
        }
    }

    func reset() {
        system = 0
        microphone = 0
        systemState = .off
        microphoneState = .off
    }

    /// Loudness on a 0…1 scale that matches how loud it sounds
    /// (decibels: −60 dB and below → 0, −12 dB and above → 1).
    static func meter(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let meanSquare = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        guard meanSquare > 0 else { return 0 }
        let decibels = 10 * log10(meanSquare)
        return min(1, max(0, (decibels + 60) / 48))
    }
}

/// The translucent command bar: an input row plus a toolbar row of feature icons.
struct OverlayBarView: View {
    @ObservedObject var model: AnswerModel
    let levels: AudioLevels
    @State private var hoverTip: String = ""   // custom tooltip (reliable on overlay panel)

    var onSubmit: (String) -> Void
    var onToggleListen: () -> Void
    var onToggleAutoAnswer: () -> Void
    var onToggleInvisible: () -> Void
    var onReadScreen: () -> Void
    var onScreenshot: () -> Void
    var onUploadFile: () -> Void
    var onSelectModel: (String) -> Void
    var onRefreshModels: () -> Void
    var onEndSession: () -> Void
    var onOpenSettings: () -> Void
    @State private var openedSession: ArchivedSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Collapsible conversation / history box.
            if model.showHistory {
                historyBox
            } else if model.hasConversation && !model.collapsed {
                conversationBox
            }

            inputRow
            toolbarRow
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
        // Fill whatever size the window is dragged to; the conversation box
        // absorbs the extra height and the input/toolbar rows stay pinned.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    // MARK: - Conversation box (continuous session log)

    private var conversationBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Session header: listening meters (when on) and an End Session button.
            HStack(spacing: 8) {
                Circle().fill(.green).frame(width: 7, height: 7)
                Text("Session").font(.caption).foregroundStyle(.secondary)
                if model.listening {
                    ListeningStrip(levels: levels)
                }
                Spacer()
                Button(action: onEndSession) {
                    Label("End", systemImage: "stop.circle")
                        .labelStyle(.titleAndIcon).font(.caption)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("End this session (archived to History)")
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // Everything that already happened this session.
                        ForEach(model.sessionItems) { item in
                            sessionItemView(item)
                        }
                        // The in-progress answer (streaming), not yet committed.
                        if !model.answer.isEmpty {
                            answerView(model.answer, contextLabel: model.contextLabel,
                                       query: model.query)
                        }
                        // What is being said right now, not yet committed.
                        if !model.liveThem.isEmpty || !model.liveMe.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                if !model.liveThem.isEmpty { speechLine(.them, model.liveThem, live: true) }
                                if !model.liveMe.isEmpty { speechLine(.me, model.liveMe, live: true) }
                            }
                        }
                        if !model.status.isEmpty {
                            Text(model.status).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Grow with the window: the box takes whatever height the user
                // has dragged, down to a readable minimum.
                .frame(minHeight: 120, maxHeight: .infinity)
                // Throttle auto-scroll: only when the number of items changes or
                // the streaming text grows by a chunk — not on every token (which
                // triggers "update multiple times per frame").
                .onChange(of: model.sessionItems.count) {
                    withAnimation(.none) { proxy.scrollTo("bottom") }
                }
                .onChange(of: model.answer.count / 40) {
                    withAnimation(.none) { proxy.scrollTo("bottom") }
                }
                .onChange(of: (model.liveThem.count + model.liveMe.count) / 40) {
                    withAnimation(.none) { proxy.scrollTo("bottom") }
                }
                .onChange(of: transcriptLength / 40) {
                    withAnimation(.none) { proxy.scrollTo("bottom") }
                }
                .onChange(of: model.status) {
                    withAnimation(.none) { proxy.scrollTo("bottom") }
                }
            }
        }
    }

    /// Length of the newest transcript block, so the view follows it as it grows.
    private var transcriptLength: Int {
        guard case .transcript(let turns)? = model.sessionItems.last?.kind else { return 0 }
        return turns.reduce(0) { $0 + $1.text.count }
    }

    @ViewBuilder
    private func sessionItemView(_ item: SessionItem) -> some View {
        switch item.kind {
        case .exchange(let q, let a, let ctx):
            answerView(a, contextLabel: ctx, query: q)
        case .transcript(let turns):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(turns) { turn in speechLine(turn.speaker, turn.text, live: false) }
            }
        }
    }

    /// One line of the conversation: who spoke, then what they said. Live
    /// (still being spoken) text is dimmed until it is committed.
    private func speechLine(_ speaker: Speaker, _ text: String, live: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(speaker.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(speaker == .them ? Color.blue : Color.green)
                .frame(width: 36, alignment: .leading)
            Text(text)
                .font(.callout)
                .italic(live)
                .foregroundStyle(live ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func answerView(_ answer: String, contextLabel: String, query: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !query.isEmpty {
                Text(query)
                    .font(.callout)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !contextLabel.isEmpty {
                Text(contextLabel).font(.caption).foregroundStyle(.secondary)
            }
            AnswerText(text: answer)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).help("Copy answer")
        }
    }

    // MARK: - History (archived sessions)

    private var historyBox: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if let opened = openedSession {
                        Button { openedSession = nil } label: {
                            Label("Sessions", systemImage: "chevron.left").font(.caption)
                        }.buttonStyle(.plain)
                        Spacer()
                        Text(opened.title).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("History").font(.headline)
                        Spacer()
                        Button("Done") { model.showHistory = false }.buttonStyle(.plain).font(.caption)
                    }
                }

                if let opened = openedSession {
                    ForEach(opened.items) { item in sessionItemView(item) }
                } else if model.archived.isEmpty {
                    Text("No past sessions yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(model.archived.reversed()) { session in
                        Button { openedSession = session } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.title).font(.callout)
                                    Text("\(session.items.count) items")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
        }
        .frame(minHeight: 140, maxHeight: .infinity)
    }

    // MARK: - Input row

    private var inputRow: some View {
        HStack(spacing: 8) {
            TextField(model.placeholder, text: $model.draft)
                .textFieldStyle(.plain)
                .font(.body)
                .onSubmit(submit)
            Button(action: submit) {
                Image(systemName: "return")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(6)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Toolbar row (icon-only, Cluely-style)

    private var toolbarRow: some View {
        HStack(spacing: 18) {
            // Upload a file (image/PDF/text) as context.
            iconButton("paperclip", active: false, activeColor: .primary,
                       tip: "Upload a file (image, PDF, or text) as context", action: onUploadFile)

            // Screenshot a region → vision model.
            iconButton("camera.viewfinder", active: false, activeColor: .primary,
                       tip: "Screenshot a region and solve it", action: onScreenshot)

            // Listen — waveform, blue + filled when active.
            iconButton(model.listening ? "waveform.circle.fill" : "waveform",
                       active: model.listening, activeColor: .blue,
                       tip: model.listening ? "Stop listening" : "Listen to the meeting and your microphone",
                       action: onToggleListen)

            // Auto-answer — while listening, answer as soon as they stop talking.
            iconButton(model.autoAnswer ? "bolt.fill" : "bolt.slash",
                       active: model.autoAnswer, activeColor: .yellow,
                       tip: model.autoAnswer ? "Auto-answer is on: answers when they stop talking — click to turn off"
                                             : "Auto-answer is off — click to answer whenever they stop talking",
                       action: onToggleAutoAnswer)

            // Read Screen — a text-viewfinder (distinct from the invisibility eye).
            iconButton("text.viewfinder", active: false, activeColor: .primary,
                       tip: "Read the question on your screen", action: onReadScreen)

            // Invisibility — open eye (visible) vs crossed eye + green (invisible).
            iconButton(model.invisible ? "eye.slash.fill" : "eye",
                       active: model.invisible, activeColor: .green,
                       tip: model.invisible ? "Invisible to screen-share — click to show"
                                            : "Visible — click to hide from screen-share",
                       action: onToggleInvisible)

            Divider().frame(height: 16)

            // History.
            iconButton("clock.arrow.circlepath", active: model.showHistory, activeColor: .accentColor,
                       tip: "History", action: { model.showHistory.toggle() })

            // Collapse / expand the conversation box.
            iconButton(model.collapsed ? "chevron.up" : "chevron.down", active: false, activeColor: .primary,
                       tip: model.collapsed ? "Expand conversation" : "Collapse conversation",
                       action: { model.collapsed.toggle() })

            // Settings.
            iconButton("slider.horizontal.3", active: false, activeColor: .primary,
                       tip: "Settings — provider, models & modes", action: onOpenSettings)

            Spacer()

            // Tooltip text (shows on hover — reliable on our overlay panel).
            if !hoverTip.isEmpty {
                Text(hoverTip)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            // Model picker — lists the models of the ACTIVE provider only.
            Menu {
                if !model.providerName.isEmpty {
                    Section(model.providerName) {
                        if model.availableModels.isEmpty {
                            Text(model.modelsNote.isEmpty ? "No models found" : model.modelsNote)
                        }
                        ForEach(model.availableModels, id: \.self) { name in
                            Button {
                                onSelectModel(name)
                            } label: {
                                if name == model.currentModel {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("Refresh list", action: onRefreshModels)
                Button("Change provider…", action: onOpenSettings)
            } label: {
                Label(model.currentModel.isEmpty ? "Model" : model.currentModel, systemImage: "cpu")
                    .labelStyle(.titleAndIcon).font(.caption)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func iconButton(_ symbol: String, active: Bool, activeColor: Color,
                            tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(active ? activeColor : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tip)   // native tooltip (fallback)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) {
                hoverTip = inside ? tip : ""
            }
        }
    }

    private func submit() {
        let q = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        model.draft = ""
        onSubmit(q)
    }
}

// MARK: - Listening meters

/// Two tiny meters next to "Session" while listening: one for the meeting
/// audio, one for the microphone. They move when sound arrives, and show a
/// warning icon (with the reason on hover) for a source that isn't capturing.
private struct ListeningStrip: View {
    @ObservedObject var levels: AudioLevels

    var body: some View {
        HStack(spacing: 10) {
            meter("speaker.wave.2.fill", unavailableIcon: "speaker.slash.fill",
                  name: "Meeting audio", level: levels.system, state: levels.systemState)
            meter("mic.fill", unavailableIcon: "mic.slash.fill",
                  name: "Microphone", level: levels.microphone, state: levels.microphoneState)
        }
        .padding(.leading, 4)
    }

    @ViewBuilder
    private func meter(_ icon: String, unavailableIcon: String, name: String,
                       level: Float, state: AudioLevels.SourceState) -> some View {
        switch state {
        case .on:
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 9)).foregroundStyle(.secondary)
                HStack(spacing: 1.5) {
                    ForEach(0 ..< 5, id: \.self) { bar in
                        Capsule()
                            .fill(level > Float(bar) / 5 + 0.05 ? Color.green : Color.secondary.opacity(0.3))
                            .frame(width: 2.5, height: 9)
                    }
                }
            }
            .help("\(name): listening")
        case .starting:
            Image(systemName: icon).font(.system(size: 9)).foregroundStyle(.secondary.opacity(0.5))
                .help("\(name): starting…")
        case .retrying(let reason):
            Image(systemName: icon).font(.system(size: 9)).foregroundStyle(.orange.opacity(0.8))
                .help("\(name) \(reason)")
        case .unavailable(let reason):
            Image(systemName: unavailableIcon).font(.system(size: 9)).foregroundStyle(.orange)
                .help("\(name): \(reason)")
        case .off:
            EmptyView()
        }
    }
}

// MARK: - Answer rendering

/// Renders a model's answer: fenced code blocks in a monospaced box, everything
/// else as text with inline Markdown (**bold**, `code`, links) applied. Works on
/// a half-finished answer too, so it can be used while the text streams in.
private struct AnswerText: View {
    let text: String

    private enum Block {
        case prose(String)
        case code(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(in: text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let prose):
                    Text(Self.inlineMarkdown(prose))
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let code):
                    Text(code)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    /// Split on ``` fences. An unclosed fence (mid-stream) runs to the end.
    private static func blocks(in text: String) -> [Block] {
        var blocks: [Block] = []
        var current: [Substring] = []
        var inCode = false

        func flush() {
            let joined = current.joined(separator: "\n")
            current.removeAll()
            if inCode {
                if !joined.isEmpty { blocks.append(.code(joined)) }
            } else {
                let trimmed = joined.trimmingCharacters(in: .newlines)
                if !trimmed.isEmpty { blocks.append(.prose(trimmed)) }
            }
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
            } else {
                current.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func inlineMarkdown(_ prose: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: prose, options: options)) ?? AttributedString(prose)
    }
}

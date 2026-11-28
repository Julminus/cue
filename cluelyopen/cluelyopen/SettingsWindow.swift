//
//  SettingsWindow.swift
//  cluelyopen
//
//  Tabbed settings: Provider (where answers come from, and which model),
//  Speech (Listen), Modes (coding personas), Materials, Permissions, About.
//

import AppKit
import SwiftUI
import Combine
import OpenCluelyCore

struct SettingsRoot: View {
    let settings: OpenCluelyCore.Settings
    let modes: ModesManager
    let permissions: PermissionsManager
    /// Whisper models bundled in the app, e.g. ["base.en"].
    let whisperModels: [String]
    /// Called when the provider, key or model changed, so the overlay can follow.
    var onChange: () -> Void = {}

    @State private var provider: Provider
    @State private var apiKey: String
    @State private var textModel: String
    /// Empty = "use the answer model" (cloud providers only).
    @State private var visionModel: String
    @State private var customModel = ""
    @State private var localThinking: Bool

    // What the selected provider says it offers.
    @State private var catalog: [ModelInfo] = []
    @State private var catalogNote = ""
    @State private var loadingCatalog = false
    @State private var reloadToken = 0

    @State private var whisperModel: String
    @State private var speechLanguage: String
    @State private var captureMicrophone: Bool
    @State private var autoAnswer: Bool

    @State private var activeModeID: String
    @State private var materials: String

    @State private var hasScreen = false
    @State private var hasAccess = false
    @State private var hasMicrophone = false
    private let ticker = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    init(settings: OpenCluelyCore.Settings, modes: ModesManager, permissions: PermissionsManager,
         whisperModels: [String], onChange: @escaping () -> Void = {}) {
        self.settings = settings
        self.modes = modes
        self.permissions = permissions
        self.whisperModels = whisperModels
        self.onChange = onChange

        let provider = settings.provider
        _provider = State(initialValue: provider)
        _apiKey = State(initialValue: settings.apiKey(for: provider))
        _textModel = State(initialValue: settings.textModel)
        _visionModel = State(initialValue: Self.visionSelection(settings, provider))
        _localThinking = State(initialValue: settings.localModelThinking)

        let whisper = whisperModels.contains(settings.whisperModel) ? settings.whisperModel
                                                                    : (whisperModels.first ?? settings.whisperModel)
        _whisperModel = State(initialValue: whisper)
        _speechLanguage = State(initialValue: settings.speechLanguage)
        _captureMicrophone = State(initialValue: settings.captureMicrophone)
        _autoAnswer = State(initialValue: settings.autoAnswer)

        _activeModeID = State(initialValue: modes.activeMode.id)
        _materials = State(initialValue: settings.referenceMaterials)
    }

    /// What the vision picker should show: for cloud providers an unset vision
    /// model means "same as the answer model", shown as the empty selection.
    private static func visionSelection(_ settings: OpenCluelyCore.Settings, _ provider: Provider) -> String {
        provider == .ollama ? settings.visionModel(for: .ollama)
                            : (settings.chosenVisionModel(for: provider) ?? "")
    }

    var body: some View {
        TabView {
            providerTab.tabItem { Label("Provider", systemImage: "cloud") }
            speechTab.tabItem { Label("Speech", systemImage: "waveform") }
            modesTab.tabItem { Label("Modes", systemImage: "person.crop.rectangle.stack") }
            materialsTab.tabItem { Label("Materials", systemImage: "doc.text") }
            permissionsTab.tabItem { Label("Permissions", systemImage: "lock.shield") }
            aboutTab.tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(minWidth: 620, idealWidth: 640, minHeight: 480, idealHeight: 520)
        .onReceive(ticker) { _ in refreshPermissions() }
        .onAppear(perform: refreshPermissions)
    }

    private func refreshPermissions() {
        hasScreen = permissions.hasScreenRecording
        hasAccess = permissions.hasAccessibility
        hasMicrophone = permissions.hasMicrophone
        // The bolt on the overlay switches this too, while this window is open.
        if autoAnswer != settings.autoAnswer { autoAnswer = settings.autoAnswer }
    }

    // MARK: Provider (local vs BYOK cloud) and its models

    private var providerTab: some View {
        Form {
            Section("Inference provider") {
                Picker("Provider", selection: $provider) {
                    ForEach(Provider.allCases, id: \.self) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .onChange(of: provider) { _, new in
                    // Each provider has its own key and its own models; show the
                    // ones saved for the provider just selected.
                    settings.provider = new
                    apiKey = settings.apiKey(for: new)
                    textModel = settings.textModel
                    visionModel = Self.visionSelection(settings, new)
                    customModel = ""
                    catalog = []
                    catalogNote = ""
                    onChange()
                }
                Text(provider == .ollama
                     ? "Runs 100% locally via Ollama. No key, no cloud, fully private."
                     : "Cloud provider — your API key is sent directly to \(provider.displayName), never through any Cue server.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if provider.needsAPIKey {
                Section("\(provider.displayName) API key") {
                    SecureField("Paste your API key", text: $apiKey)
                        .onChange(of: apiKey) { _, new in settings.setAPIKey(new, for: provider) }
                    Text(keyHint)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Models") {
                Picker("Answers", selection: $textModel) {
                    ForEach(textOptions, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: textModel) { _, new in
                    settings.textModel = new
                    onChange()
                }

                Picker("Screenshots & images", selection: $visionModel) {
                    if provider != .ollama { Text("Same as answers").tag("") }
                    ForEach(visionOptions, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: visionModel) { _, new in settings.visionModel = new }

                if provider.needsAPIKey {
                    HStack {
                        TextField("Other model ID", text: $customModel, prompt: Text("e.g. \(provider.defaultTextModel)"))
                            .onSubmit(useCustomModel)
                        Button("Use", action: useCustomModel)
                            .disabled(customModel.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                HStack(spacing: 6) {
                    if loadingCatalog { ProgressView().controlSize(.small) }
                    Text(catalogStatus)
                        .font(.caption)
                        .foregroundStyle(catalogNote.isEmpty ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Refresh") { reloadToken += 1 }.font(.caption)
                }
            }

            if provider == .ollama {
                Section("Reasoning models") {
                    Toggle("Let reasoning models think before answering", isOn: $localThinking)
                        .onChange(of: localThinking) { _, new in settings.localModelThinking = new }
                    Text("Models such as qwen3 or deepseek-r1 can reason silently before they reply. Off (the default) they answer straight away; on they can be more accurate on hard problems, but the first word may take many seconds.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        // Ask the provider what it offers — again whenever the provider or key changes.
        .task(id: "\(provider.rawValue)|\(apiKey)|\(reloadToken)") { await loadCatalog() }
    }

    private var textOptions: [String] {
        var options = catalog.map(\.id)
        if !options.contains(textModel) { options.insert(textModel, at: 0) }
        return options
    }

    private var visionOptions: [String] {
        var options = catalog.filter(\.supportsVision).map(\.id)
        if !visionModel.isEmpty, !options.contains(visionModel) { options.insert(visionModel, at: 0) }
        return options
    }

    private var catalogStatus: String {
        if !catalogNote.isEmpty { return catalogNote }
        if loadingCatalog { return "Checking which models \(provider.shortName) offers…" }
        if catalog.isEmpty { return "" }
        if provider == .ollama, !catalog.contains(where: \.supportsVision) {
            return "\(catalog.count) models installed, none can read images. For screenshots: ollama pull llava"
        }
        return provider == .ollama ? "\(catalog.count) models installed in Ollama."
                                   : "\(catalog.count) models available with this key."
    }

    private func useCustomModel() {
        let name = customModel.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        textModel = name
        customModel = ""
    }

    private func loadCatalog() async {
        let provider = provider
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // Wait for a pause in typing rather than asking on every keystroke.
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard !Task.isCancelled else { return }

        loadingCatalog = true
        defer { loadingCatalog = false }
        do {
            let models = try await ModelCatalog.models(for: provider, apiKey: key)
            guard !Task.isCancelled else { return }
            catalog = models
            catalogNote = provider == .ollama && models.isEmpty
                ? "Ollama has no models installed. In Terminal: ollama pull qwen2.5-coder:7b" : ""
            if provider == .ollama {
                // A saved local model that isn't installed can't be used; show
                // (and save) one that is.
                let text = ModelCatalog.resolve(saved: textModel, in: models)
                if text != textModel { textModel = text }
                let vision = ModelCatalog.resolve(saved: visionModel, in: models, needsVision: true)
                if vision != visionModel { visionModel = vision }
            }
        } catch {
            guard !Task.isCancelled else { return }
            catalog = []
            catalogNote = ErrorPresenter.message(for: error, provider: provider, model: textModel)
        }
        onChange()
    }

    private var keyHint: String {
        switch provider {
        case .openai: return "Get one at platform.openai.com/api-keys"
        case .anthropic: return "Get one at console.anthropic.com"
        case .gemini: return "Get one at aistudio.google.com/apikey"
        case .ollama: return ""
        }
    }

    // MARK: Speech (Listen)

    private static let languages: [(code: String, name: String)] = [
        ("auto", "Detect automatically"), ("en", "English"), ("id", "Indonesian"), ("jw", "Javanese"),
        ("ms", "Malay"), ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"), ("hi", "Hindi"),
        ("ar", "Arabic"), ("es", "Spanish"), ("fr", "French"), ("de", "German"), ("pt", "Portuguese"),
        ("ru", "Russian"),
    ]

    private var speechTab: some View {
        Form {
            Section("What Listen hears") {
                Toggle("Also transcribe my microphone", isOn: $captureMicrophone)
                    .onChange(of: captureMicrophone) { _, new in settings.captureMicrophone = new }
                Text("Listen always transcribes the audio playing on this Mac — the other people in a call — shown as “Them”. With this on it also transcribes your own voice, shown as “Me”. Without headphones your microphone also picks up the speakers; that echo is recognised and left out.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Answering") {
                Toggle("Answer automatically when they stop talking", isOn: $autoAnswer)
                    .onChange(of: autoAnswer) { _, new in
                        settings.autoAnswer = new
                        onChange()
                    }
                Text("While Listen is on, Cue asks for an answer the moment the other side finishes speaking — no need to press ⌘↩. A bare “okay” or “got it” is ignored, and if the model finds nothing to answer it shows nothing. An answer you are reading is never cut short by a newer one; they follow one another. With a cloud provider this sends the conversation so far to it each time they stop, not only when you ask. The bolt on the overlay switches it too.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Speech recognition") {
                if whisperModels.isEmpty {
                    Text("No speech model is bundled with the app. Download ggml-base.en.bin into cluelyopen/cluelyopen/ (see the README) and build again.")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("Whisper model", selection: $whisperModel) {
                        ForEach(whisperModels, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: whisperModel) { _, new in settings.whisperModel = new }

                    if WhisperEngine.isMultilingual(whisperModel) {
                        Picker("Spoken language", selection: $speechLanguage) {
                            ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                        }
                        .onChange(of: speechLanguage) { _, new in settings.speechLanguage = new }
                    }
                }
                Text(speechHint)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private var speechHint: String {
        var hint = "Only models bundled into the app are listed. Larger models are more accurate but slower. Changes apply the next time you start Listen."
        if !whisperModels.isEmpty, !WhisperEngine.isMultilingual(whisperModel) {
            hint += " “\(whisperModel)” understands English only — for other languages add a multilingual model such as ggml-small.bin (see the README)."
        }
        return hint
    }

    // MARK: Modes

    private var modesTab: some View {
        HStack(spacing: 0) {
            List(modes.builtInModes, selection: $activeModeID) { mode in
                HStack {
                    VStack(alignment: .leading) {
                        Text(mode.name).font(.callout).bold()
                    }
                    Spacer()
                    if mode.id == activeModeID {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.blue)
                    }
                }
                .tag(mode.id)
                .contentShape(Rectangle())
                .onTapGesture { activeModeID = mode.id }
            }
            .frame(width: 200)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                let mode = modes.builtInModes.first { $0.id == activeModeID } ?? modes.builtInModes[0]
                Text(mode.name).font(.title3).bold()
                Text(mode.systemPrompt.isEmpty
                     ? "Baseline mode — no custom prompt."
                     : mode.systemPrompt)
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Set Active") {
                    modes.setActive(id: activeModeID)
                }
                .disabled(modes.activeMode.id == activeModeID)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Materials (resume / reference docs, always in context)

    private var materialsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reference Materials").font(.title3).bold()
            Text("Your resume, project notes, or any reference text. This is always given to the model as context, so it can answer resume/project/behavioral questions — not just DSA.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button {
                    if let file = FileImport.pickFile(), case .text(let t, let name) = file {
                        let header = "\n\n--- \(name) ---\n"
                        materials += (materials.isEmpty ? "" : header) + t
                        settings.referenceMaterials = materials
                    }
                } label: {
                    Label("Add file (PDF / text)", systemImage: "plus.circle")
                }
                Spacer()
                Button("Clear") {
                    materials = ""
                    settings.referenceMaterials = ""
                }.foregroundStyle(.red)
                Text("\(materials.count) chars").font(.caption).foregroundStyle(.secondary)
            }

            TextEditor(text: $materials)
                .font(.system(.callout, design: .monospaced))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.3)))
                .onChange(of: materials) { settings.referenceMaterials = $1 }

            Text("Tip: keep it concise — very long materials use more tokens and slow answers.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(4)
    }

    // MARK: Permissions

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Permissions").font(.title3).bold()
            Text("Cue uses these macOS permissions. Everything runs locally — these only gate OS capabilities.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            permissionRow(
                title: "Screen Recording",
                subtitle: "Captures meeting audio, reads your screen, and takes screenshots.",
                granted: hasScreen,
                open: { permissions.openScreenRecordingSettings() }
            )
            permissionRow(
                title: "Microphone",
                subtitle: "Lets Listen transcribe your own voice as well as the meeting.",
                granted: hasMicrophone,
                open: { permissions.requestMicrophone() }
            )
            permissionRow(
                title: "Accessibility",
                subtitle: "Enables global keyboard shortcuts (⌘\\, ⌘↩, ⌘+arrows).",
                granted: hasAccess,
                open: { permissions.openAccessibilitySettings() }
            )

            Text("If you just enabled a permission, you may need to quit and relaunch Cue for it to take effect.")
                .font(.caption2).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func permissionRow(title: String, subtitle: String, granted: Bool, open: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(granted ? "Granted" : "Not granted")
                    .font(.caption).foregroundStyle(granted ? .green : .orange)
                Button(granted ? "Open Settings" : "Grant…", action: open).font(.caption)
            }
        }
        .padding(12)
        .background(.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: About

    private var aboutTab: some View {
        VStack(spacing: 10) {
            Text("Cue").font(.largeTitle).bold()
            Text("Free, open-source interview assistant that runs on your Mac.")
                .foregroundStyle(.secondary)
            Text("Speech recognition (whisper.cpp) and screen reading always run on-device. Answers come from a local Ollama model, or — if you choose one in Provider — from a cloud model using your own API key.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Divider().padding(.vertical, 6)
            Text("Invisibility hides the overlay from default screen-share, but not from ScreenCaptureKit recorders on macOS 15+.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

final class SettingsWindowController {
    private var window: NSWindow?

    func show(settings: OpenCluelyCore.Settings, modes: ModesManager, permissions: PermissionsManager,
              whisperModels: [String], onChange: @escaping () -> Void = {}) {
        // Build the view afresh every time, so it always opens showing the
        // current values (the model may have been changed from the overlay).
        let root = SettingsRoot(settings: settings, modes: modes, permissions: permissions,
                                whisperModels: whisperModels, onChange: onChange)
        let controller = NSHostingController(rootView: root)

        if let window {
            window.contentViewController = controller
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // Let the hosting controller size the window to the SwiftUI content so
        // the window and the TabView agree on dimensions (otherwise the tab bar
        // overflows into the "Navigation Tab Bar" menu and the window mis-sizes).
        let w = NSWindow(contentViewController: controller)
        w.styleMask = [.titled, .closable]
        w.title = "Cue Settings"
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 640, height: 520))
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }
}

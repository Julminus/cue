import Foundation

public protocol KeyValueStore: AnyObject {
    func string(forKey key: String) -> String?
    func setString(_ value: String, forKey key: String)
    func double(forKey key: String) -> Double?
    func setDouble(_ value: Double, forKey key: String)
}

extension UserDefaults: KeyValueStore {
    public func string(forKey key: String) -> String? {
        object(forKey: key) as? String
    }
    public func setString(_ value: String, forKey key: String) {
        set(value, forKey: key)
    }
    public func double(forKey key: String) -> Double? {
        object(forKey: key) as? Double
    }
    public func setDouble(_ value: Double, forKey key: String) {
        set(value, forKey: key)
    }
}

public final class Settings {
    private let store: KeyValueStore
    private let defaultTextModel: String
    private let defaultVisionModel: String

    public init(store: KeyValueStore, tier: RAMTier) {
        self.store = store
        self.defaultTextModel = Self.defaultText(for: tier)
        self.defaultVisionModel = Self.defaultVision(for: tier)
    }

    // MARK: - Models
    //
    // Model names are stored PER PROVIDER. A model name only means something to
    // the provider it belongs to ("qwen3:4b" is an Ollama model, "gemini-2.5-flash"
    // a Gemini one), so each provider remembers its own choice and switching
    // providers can never leave one provider pointed at another's model.

    /// The text model for the active provider.
    public var textModel: String {
        get { textModel(for: provider) }
        set { setTextModel(newValue, for: provider) }
    }

    /// The vision model for the active provider.
    public var visionModel: String {
        get { visionModel(for: provider) }
        set { setVisionModel(newValue, for: provider) }
    }

    public func textModel(for provider: Provider) -> String {
        if let saved = savedModel("textModel", provider) { return saved }
        return provider == .ollama ? defaultTextModel : provider.defaultTextModel
    }

    public func setTextModel(_ name: String, for provider: Provider) {
        store.setString(name, forKey: Self.modelKey("textModel", provider))
    }

    public func visionModel(for provider: Provider) -> String {
        if let saved = savedModel("visionModel", provider) { return saved }
        // Cloud chat models read images themselves, so unless a separate vision
        // model was chosen, screenshots go to whichever text model is selected.
        return provider == .ollama ? defaultVisionModel : textModel(for: provider)
    }

    /// The vision model explicitly chosen for `provider`, or nil if none was —
    /// in which case a cloud provider's images go to its text model.
    public func chosenVisionModel(for provider: Provider) -> String? {
        savedModel("visionModel", provider)
    }

    public func setVisionModel(_ name: String, for provider: Provider) {
        store.setString(name, forKey: Self.modelKey("visionModel", provider))
    }

    private func savedModel(_ base: String, _ provider: Provider) -> String? {
        guard let saved = store.string(forKey: Self.modelKey(base, provider)),
              !saved.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return saved
    }

    /// Ollama keeps the original un-suffixed keys so existing installs keep
    /// their local model choice; cloud providers get their own keys.
    private static func modelKey(_ base: String, _ provider: Provider) -> String {
        provider == .ollama ? base : "\(base).\(provider.rawValue)"
    }

    /// Whether local reasoning models (qwen3, deepseek-r1, …) may "think" before
    /// answering. Off by default: thinking can add many seconds of silence
    /// before the first word, which defeats a live assistant.
    public var localModelThinking: Bool {
        get { store.string(forKey: "localModelThinking") == "true" }
        set { store.setString(newValue ? "true" : "false", forKey: "localModelThinking") }
    }

    /// Local models found to ignore "don't think": they reason anyway and write
    /// it into the answer. For these, thinking is left switched on, because
    /// Ollama then delivers the reasoning separately and the answer stays clean.
    public var modelsThatMustThink: Set<String> {
        Set((store.string(forKey: "localModelsThatMustThink") ?? "")
            .split(separator: "\n").map(String.init))
    }

    public func rememberThinkingLeak(_ model: String) {
        var models = modelsThatMustThink
        guard models.insert(model).inserted else { return }
        store.setString(models.sorted().joined(separator: "\n"), forKey: "localModelsThatMustThink")
    }

    // MARK: - Speech

    public var whisperModel: String {
        // base.en — fastest practical model. Core ML accelerated. The app bundles
        // ggml-<name>.bin (+ the .mlmodelc encoder). Changeable in Settings.
        get { store.string(forKey: "whisperModel") ?? "base.en" }
        set { store.setString(newValue, forKey: "whisperModel") }
    }

    /// Whether Listen also transcribes the user's own microphone (in addition
    /// to the meeting audio coming out of the computer). On by default.
    public var captureMicrophone: Bool {
        get { store.string(forKey: "captureMicrophone") != "false" }
        set { store.setString(newValue ? "true" : "false", forKey: "captureMicrophone") }
    }

    /// Spoken language for multilingual whisper models: "auto" or an ISO 639-1
    /// code such as "en" or "id". English-only (".en") models ignore this.
    public var speechLanguage: String {
        get { store.string(forKey: "speechLanguage") ?? "auto" }
        set { store.setString(newValue, forKey: "speechLanguage") }
    }

    /// Whether Listen answers by itself as soon as the other side stops
    /// talking, instead of waiting for ⌘↩. On by default.
    public var autoAnswer: Bool {
        get { store.string(forKey: "autoAnswer") != "false" }
        set { store.setString(newValue ? "true" : "false", forKey: "autoAnswer") }
    }

    // MARK: - Overlay

    public var overlayOrigin: CGPoint {
        get {
            let x = store.double(forKey: "overlayX") ?? 200
            let y = store.double(forKey: "overlayY") ?? 200
            return CGPoint(x: x, y: y)
        }
        set {
            store.setDouble(Double(newValue.x), forKey: "overlayX")
            store.setDouble(Double(newValue.y), forKey: "overlayY")
        }
    }

    /// The user's chosen overlay size (persisted across launches so a bar they
    /// dragged larger stays that way). Defaults to the compact starting size.
    public var overlaySize: CGSize {
        get {
            let w = store.double(forKey: "overlayW") ?? 620
            let h = store.double(forKey: "overlayH") ?? 120
            return CGSize(width: w, height: h)
        }
        set {
            store.setDouble(Double(newValue.width), forKey: "overlayW")
            store.setDouble(Double(newValue.height), forKey: "overlayH")
        }
    }

    // MARK: - Context

    /// Persistent reference material (resume, project notes) that is always
    /// prepended as context to every answer, so the model knows the user's
    /// background for resume/project questions. Empty by default.
    public var referenceMaterials: String {
        get { store.string(forKey: "referenceMaterials") ?? "" }
        set { store.setString(newValue, forKey: "referenceMaterials") }
    }

    // MARK: - Provider

    /// The inference provider (local Ollama by default; cloud providers BYOK).
    public var provider: Provider {
        get { Provider(rawValue: store.string(forKey: "provider") ?? "") ?? .ollama }
        set { store.setString(newValue.rawValue, forKey: "provider") }
    }

    /// The API key for a given cloud provider (empty for Ollama). Stored per
    /// provider so switching providers keeps each key.
    public func apiKey(for provider: Provider) -> String {
        (store.string(forKey: "apiKey.\(provider.rawValue)") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func setAPIKey(_ key: String, for provider: Provider) {
        store.setString(key.trimmingCharacters(in: .whitespacesAndNewlines),
                        forKey: "apiKey.\(provider.rawValue)")
    }

    // NOTE: These are the "best free model" recommendations by RAM tier. They
    // are only DEFAULTS — the Settings window lets the user pick any pulled
    // model, and the stored choice overrides these. `qwen3-coder` (~19GB) is the
    // ideal high-tier pick but must be pulled first; users who haven't pulled it
    // change the model in Settings.
    private static func defaultText(for tier: RAMTier) -> String {
        switch tier {
        // qwen2.5-coder:7b is the best coding model that fits comfortably on a
        // 16GB Mac (~4.4GB, leaves OS headroom). qwen3-coder (~19GB) needs 32GB+.
        case .high: return "qwen2.5-coder:7b"
        case .mid, .low: return "qwen2.5-coder:7b"
        }
    }
    private static func defaultVision(for tier: RAMTier) -> String {
        switch tier {
        case .high, .mid: return "qwen2.5vl:7b"
        case .low: return "moondream"
        }
    }
}

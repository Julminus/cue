import Testing
import Foundation
@testable import OpenCluelyCore

final class InMemoryStore: KeyValueStore {
    var dict: [String: Any] = [:]
    func string(forKey k: String) -> String? { dict[k] as? String }
    func setString(_ v: String, forKey k: String) { dict[k] = v }
    func double(forKey k: String) -> Double? { dict[k] as? Double }
    func setDouble(_ v: Double, forKey k: String) { dict[k] = v }
}

@Test func defaultsForHighRAM() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    #expect(s.textModel == "qwen2.5-coder:7b")
    #expect(s.visionModel == "qwen2.5vl:7b")
    #expect(s.whisperModel == "base.en")
}

@Test func defaultsForMidRAM() {
    let s = Settings(store: InMemoryStore(), tier: .mid)
    #expect(s.textModel == "qwen2.5-coder:7b")
    #expect(s.visionModel == "qwen2.5vl:7b")
}

@Test func defaultsForLowRAM() {
    let s = Settings(store: InMemoryStore(), tier: .low)
    #expect(s.textModel == "qwen2.5-coder:7b")
    #expect(s.visionModel == "moondream")
}

@Test func persistsTextModel() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    s.textModel = "deepseek-r1"
    let reloaded = Settings(store: store, tier: .high)
    #expect(reloaded.textModel == "deepseek-r1")
}

@Test func persistsOverlayOrigin() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    s.overlayOrigin = CGPoint(x: 300, y: 400)
    let reloaded = Settings(store: store, tier: .high)
    let expected = CGPoint(x: 300, y: 400)
    #expect(reloaded.overlayOrigin.x == expected.x)
    #expect(reloaded.overlayOrigin.y == expected.y)
}

// MARK: - Models belong to their provider

@Test func eachProviderRemembersItsOwnModel() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    s.textModel = "qwen3:4b"                       // Ollama is the default provider

    s.provider = .gemini
    #expect(s.textModel == Provider.gemini.defaultTextModel)     // Gemini's own default, not Ollama's choice
    s.textModel = "gemini-3.5-flash"

    s.provider = .ollama
    #expect(s.textModel == "qwen3:4b")
    s.provider = .gemini
    #expect(s.textModel == "gemini-3.5-flash")
}

/// The state that broke answers: provider set to Gemini while the single shared
/// model setting held an Ollama model name. It must now resolve to a Gemini model.
@Test func localModelNameNeverLeaksIntoACloudProvider() {
    let store = InMemoryStore()
    store.setString("gemini", forKey: "provider")
    store.setString("qwen3:4b", forKey: "textModel")
    store.setString("gemini-2.5-flash", forKey: "visionModel")

    let s = Settings(store: store, tier: .high)
    #expect(s.textModel == Provider.gemini.defaultTextModel)
    #expect(s.visionModel == Provider.gemini.defaultTextModel)
    #expect(s.textModel(for: .ollama) == "qwen3:4b")   // the local choice is still there
}

@Test func cloudVisionFollowsTheTextModelUnlessSetSeparately() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    s.provider = .gemini
    s.textModel = "gemini-3.5-flash"
    #expect(s.visionModel == "gemini-3.5-flash")

    s.visionModel = "gemini-2.5-pro"
    #expect(s.visionModel == "gemini-2.5-pro")
    #expect(s.textModel == "gemini-3.5-flash")
}

@Test func blankSavedModelFallsBackToTheDefault() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    s.provider = .openai
    s.textModel = "   "
    #expect(s.textModel == "gpt-5")
}

// MARK: - Other settings

@Test func apiKeysAreTrimmed() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    s.setAPIKey("  sk-key-with-stray-whitespace\n", for: .openai)
    #expect(s.apiKey(for: .openai) == "sk-key-with-stray-whitespace")
}

@Test func microphoneCaptureIsOnByDefaultAndPersists() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    #expect(s.captureMicrophone)
    s.captureMicrophone = false
    #expect(Settings(store: store, tier: .high).captureMicrophone == false)
}

@Test func speechLanguageDefaultsToAuto() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    #expect(s.speechLanguage == "auto")
    s.speechLanguage = "id"
    #expect(Settings(store: store, tier: .high).speechLanguage == "id")
}

@Test func localReasoningIsOffByDefaultAndPersists() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    #expect(s.localModelThinking == false)
    s.localModelThinking = true
    #expect(Settings(store: store, tier: .high).localModelThinking)
}

@Test func remembersLocalModelsThatIgnoreDontThink() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    #expect(s.modelsThatMustThink.isEmpty)
    s.rememberThinkingLeak("qwen3:4b")
    s.rememberThinkingLeak("qwen3:4b")
    s.rememberThinkingLeak("deepseek-r1:8b")
    #expect(Settings(store: store, tier: .high).modelsThatMustThink == ["qwen3:4b", "deepseek-r1:8b"])
}

@Test func knowsWhetherAVisionModelWasExplicitlyChosen() {
    let s = Settings(store: InMemoryStore(), tier: .high)
    s.provider = .gemini
    #expect(s.chosenVisionModel(for: .gemini) == nil)        // following the text model
    s.visionModel = s.textModel                              // pinned to the same name on purpose
    #expect(s.chosenVisionModel(for: .gemini) == s.textModel)
    s.visionModel = ""                                       // back to following
    #expect(s.chosenVisionModel(for: .gemini) == nil)
}

@Test func autoAnswerIsOnByDefaultAndPersists() {
    let store = InMemoryStore()
    let s = Settings(store: store, tier: .high)
    #expect(s.autoAnswer)
    s.autoAnswer = false
    #expect(!Settings(store: store, tier: .high).autoAnswer)
    s.autoAnswer = true
    #expect(Settings(store: store, tier: .high).autoAnswer)
}

import Testing
import Foundation
@testable import OpenCluelyCore

struct ModelCatalogTests {

    @Test func ollamaUsesReportedCapabilities() {
        let json = """
        {"models":[
          {"name":"qwen3:4b","capabilities":["completion","tools","thinking"]},
          {"name":"qwen3.5:4b","capabilities":["completion","vision","thinking","tools"]},
          {"name":"nomic-embed-text:latest","capabilities":["embedding"]},
          {"name":"gemma2:9b-instruct-q8_0","capabilities":["completion"]}
        ]}
        """
        let models = ModelCatalog.parseOllama(Data(json.utf8))
        // The embedding-only model can't answer questions, so it isn't offered.
        #expect(Set(models.map(\.id)) == ["gemma2:9b-instruct-q8_0", "qwen3:4b", "qwen3.5:4b"])
        #expect(models.first?.id == "gemma2:9b-instruct-q8_0")
        #expect(models.filter(\.supportsVision).map(\.id) == ["qwen3.5:4b"])
    }

    @Test func ollamaFallsBackToNamesOnOlderVersions() {
        let json = #"{"models":[{"name":"llava:13b"},{"name":"qwen2.5-coder:7b"},{"name":"qwen2.5vl:7b"}]}"#
        let models = ModelCatalog.parseOllama(Data(json.utf8))
        #expect(models.filter(\.supportsVision).map(\.id) == ["llava:13b", "qwen2.5vl:7b"])
        #expect(models.count == 3)
    }

    /// Older Ollama versions don't say what a model can do. Embedding models
    /// can't chat — and, being tiny, would be chosen as the lightest model.
    @Test func ollamaLeavesOutEmbeddingModelsEvenWithoutCapabilities() {
        let json = #"{"models":[{"name":"nomic-embed-text:latest","size":274302450},{"name":"bge-m3:latest","size":1157672605},{"name":"qwen2.5-coder:7b","size":4683087332}]}"#
        let models = ModelCatalog.parseOllama(Data(json.utf8))
        #expect(models.map(\.id) == ["qwen2.5-coder:7b"])
        #expect(ModelCatalog.resolve(saved: "not-installed", in: models) == "qwen2.5-coder:7b")
    }

    @Test func geminiKeepsOnlyGeneralChatModels() {
        let json = """
        {"models":[
          {"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent","countTokens"]},
          {"name":"models/gemini-2.5-flash-preview-tts","supportedGenerationMethods":["generateContent"]},
          {"name":"models/gemini-2.5-flash-image","supportedGenerationMethods":["generateContent"]},
          {"name":"models/gemini-embedding-001","supportedGenerationMethods":["embedContent"]},
          {"name":"models/gemini-3.5-flash","supportedGenerationMethods":["generateContent"]},
          {"name":"models/gemini-2.5-computer-use-preview-10-2025","supportedGenerationMethods":["generateContent"]},
          {"name":"models/lyria-3.5","supportedGenerationMethods":["generateContent"]},
          {"name":"models/gemma-4-31b-it","supportedGenerationMethods":["generateContent"]}
        ]}
        """
        let models = ModelCatalog.parseGemini(Data(json.utf8))
        #expect(models.map(\.id) == ["gemini-2.5-flash", "gemini-3.5-flash"])
        #expect(models.allSatisfy { $0.supportsVision })
    }

    @Test func openAIKeepsOnlyChatModels() {
        let json = """
        {"object":"list","data":[
          {"id":"gpt-5","object":"model"},
          {"id":"gpt-5-mini","object":"model"},
          {"id":"gpt-4o-realtime-preview","object":"model"},
          {"id":"text-embedding-3-large","object":"model"},
          {"id":"gpt-4o-mini-tts","object":"model"},
          {"id":"whisper-1","object":"model"},
          {"id":"o4-mini","object":"model"},
          {"id":"gpt-image-1","object":"model"}
        ]}
        """
        #expect(ModelCatalog.parseOpenAI(Data(json.utf8)).map(\.id) == ["gpt-5", "gpt-5-mini", "o4-mini"])
    }

    @Test func anthropicListsClaudeModels() {
        let json = """
        {"data":[
          {"type":"model","id":"claude-opus-4-8","display_name":"Claude Opus 4.8"},
          {"type":"model","id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5"}
        ],"has_more":false}
        """
        #expect(ModelCatalog.parseAnthropic(Data(json.utf8)).map(\.id) == ["claude-haiku-4-5", "claude-opus-4-8"])
    }

    @Test func garbageParsesToNothing() {
        #expect(ModelCatalog.parseOllama(Data("not json".utf8)).isEmpty)
        #expect(ModelCatalog.parseGemini(Data()).isEmpty)
    }

    // MARK: resolve

    private let installed = [
        ModelInfo(id: "gemma2:9b", supportsVision: false),
        ModelInfo(id: "qwen3.5:4b", supportsVision: true),
        ModelInfo(id: "qwen3:4b", supportsVision: false),
    ]

    @Test func resolveKeepsASavedModelTheProviderHas() {
        #expect(ModelCatalog.resolve(saved: "qwen3:4b", in: installed) == "qwen3:4b")
    }

    @Test func resolveReplacesAModelTheProviderLacks() {
        #expect(ModelCatalog.resolve(saved: "qwen2.5-coder:7b", in: installed) == "gemma2:9b")
    }

    /// Nobody chose the replacement, so it should be the lightest model: quick
    /// to load and sure to fit in memory.
    @Test func resolvePrefersTheSmallestInstalledModel() {
        let json = """
        {"models":[
          {"name":"gemma2:9b-instruct-q8_0","size":9827158561,"capabilities":["completion"]},
          {"name":"qwen3.5:4b","size":3973305013,"capabilities":["completion","vision"]},
          {"name":"qwen3:4b","size":2497293931,"capabilities":["completion"]}
        ]}
        """
        let models = ModelCatalog.parseOllama(Data(json.utf8))
        #expect(ModelCatalog.resolve(saved: "claude-opus-4-8", in: models) == "qwen3:4b")
        #expect(ModelCatalog.resolve(saved: "llava", in: models, needsVision: true) == "qwen3.5:4b")
        #expect(ModelCatalog.resolve(saved: "gemma2:9b-instruct-q8_0", in: models) == "gemma2:9b-instruct-q8_0")
    }

    @Test func resolveForVisionPicksAModelThatCanSee() {
        #expect(ModelCatalog.resolve(saved: "qwen2.5vl:7b", in: installed, needsVision: true) == "qwen3.5:4b")
        // A text-only model is not acceptable for images even if it is installed.
        #expect(ModelCatalog.resolve(saved: "qwen3:4b", in: installed, needsVision: true) == "qwen3.5:4b")
    }

    @Test func resolveLeavesTheChoiceAloneWhenNothingIsKnown() {
        #expect(ModelCatalog.resolve(saved: "gemini-2.5-flash", in: []) == "gemini-2.5-flash")
    }

    // MARK: fetching

    @Test func missingCloudKeyFailsWithoutARequest() async {
        await #expect(throws: LLMError.missingAPIKey) {
            _ = try await ModelCatalog.models(for: .gemini, apiKey: "")
        }
    }
}

struct ErrorPresenterTests {
    @Test func cloudModelErrorNamesTheRightProvider() {
        let message = ErrorPresenter.message(for: LLMError.modelMissing("qwen3:4b"), provider: .gemini, model: "qwen3:4b")
        #expect(message.contains("Gemini"))
        #expect(message.contains("qwen3:4b"))
        #expect(!message.contains("Ollama"))
    }

    @Test func localModelErrorSaysHowToGetTheModel() {
        let message = ErrorPresenter.message(for: LLMError.modelMissing("llava"), provider: .ollama, model: "llava")
        #expect(message.contains("ollama pull llava"))
    }

    @Test func rejectedKeyPointsAtSettings() {
        let message = ErrorPresenter.message(for: LLMError.api(status: 401, message: "Incorrect API key provided."),
                                             provider: .openai, model: "gpt-5")
        #expect(message.contains("API key"))
        #expect(message.contains("Settings"))
        #expect(message.contains("Incorrect API key provided."))
    }

    @Test func quotaErrorsAreRecognised() {
        let message = ErrorPresenter.message(for: LLMError.api(status: 429, message: "Quota exceeded"),
                                             provider: .gemini, model: "gemini-2.5-flash")
        #expect(message.contains("quota"))
    }

    @Test func unusableCloudModelShowsTheProvidersReason() {
        let error = LLMError.modelUnavailable(model: "gemini-2.5-flash", detail: "This model is no longer available to new users.")
        let message = ErrorPresenter.message(for: error, provider: .gemini, model: "gemini-2.5-flash")
        #expect(message.contains("no longer available to new users"))
        #expect(message.contains("model menu"))
        #expect(error.unusableModel == "gemini-2.5-flash")
        #expect(LLMError.http(500).unusableModel == nil)
    }

    @Test func missingKeyAndOllamaDownAreActionable() {
        #expect(ErrorPresenter.message(for: LLMError.missingAPIKey, provider: .anthropic, model: "m").contains("Settings"))
        #expect(ErrorPresenter.message(for: LLMError.notRunning, provider: .ollama, model: "m").contains("Ollama isn't running"))
    }

    @Test func networkProblemsAreExplained() {
        let offline = ErrorPresenter.message(for: URLError(.notConnectedToInternet), provider: .gemini, model: "m")
        #expect(offline.contains("internet"))
        let slow = ErrorPresenter.message(for: URLError(.timedOut), provider: .ollama, model: "m")
        #expect(slow.contains("too long"))
    }
}

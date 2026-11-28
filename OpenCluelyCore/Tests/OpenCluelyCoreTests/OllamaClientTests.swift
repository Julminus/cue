import Testing
import Foundation
@testable import OpenCluelyCore

struct OllamaClientTests {

    @Test func streamsTokensInOrder() async throws {
        let server = StubServer()
        server.respond("""
        {"message":{"content":"Hello"},"done":false}
        {"message":{"content":" world"},"done":true}
        """)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        let out = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        #expect(out == "Hello world")
    }

    @Test func http404MapsToModelMissing() async {
        let server = StubServer()
        server.respond(status: 404)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.modelMissing("ghost")) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "ghost", images: []))
        }
    }

    @Test func http500MapsToHTTPError() async {
        let server = StubServer()
        server.respond(status: 500)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.http(500)) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        }
    }

    @Test func errorBodyIsSurfaced() async {
        let server = StubServer()
        server.respond(status: 500, #"{"error":"model requires more system memory (9.1 GiB) than is available (6.2 GiB)"}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.api(status: 500, message: "model requires more system memory (9.1 GiB) than is available (6.2 GiB)")) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        }
    }

    /// Reasoning models stream their thinking in a separate field with empty
    /// `content`; only the answer itself should come through.
    @Test func reasoningChunksAreNotPartOfTheAnswer() async throws {
        let server = StubServer()
        server.respond("""
        {"message":{"role":"assistant","content":"","thinking":"Hmm"},"done":false}
        {"message":{"role":"assistant","content":"","thinking":", the user wants a sum"},"done":false}
        {"message":{"role":"assistant","content":"four"},"done":false}
        {"message":{"role":"assistant","content":""},"done":true,"done_reason":"stop"}
        """)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        let out = try await collect(try await client.chat(system: "s", user: "u", model: "qwen3:4b", images: []))
        #expect(out == "four")
    }

    /// A reasoning model can spend its whole budget thinking and never answer.
    /// That must be reported, not shown as an empty reply.
    @Test func onlyReasoningAndNoAnswerIsAnEmptyResponse() async {
        let server = StubServer()
        server.respond("""
        {"message":{"role":"assistant","content":"","thinking":"Let me consider every case…"},"done":false}
        {"message":{"role":"assistant","content":""},"done":true,"done_reason":"length"}
        """)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session, think: true)
        await #expect(throws: LLMError.emptyResponse(reason: "stopped: length")) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "qwen3:4b", images: []))
        }
    }

    @Test func turnsThinkingOffByDefaultAndStreams() async throws {
        let server = StubServer()
        server.respond(#"{"message":{"content":"ok"},"done":true}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        _ = try await collect(try await client.chat(system: "sys", user: "hi", model: "qwen3:4b", images: []))

        let request = try #require(server.requests.first)
        #expect(request.url.path == "/api/chat")
        #expect(request.json["think"] as? Bool == false)
        #expect(request.json["stream"] as? Bool == true)
        #expect(request.json["model"] as? String == "qwen3:4b")
    }

    @Test func thinkingCanBeLeftToTheModel() async throws {
        let server = StubServer()
        server.respond(#"{"message":{"content":"ok"},"done":true}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session, think: true)
        _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        #expect(server.requests.first?.json["think"] == nil)
    }

    /// Older Ollama versions answer 400 when `think` is sent to a model that
    /// can't reason. The request must then be retried without it.
    @Test func retriesWithoutThinkWhenTheModelRejectsIt() async throws {
        let server = StubServer()
        server.respond(sequence: [
            (400, #"{"error":"registry.ollama.ai/library/gemma2:9b does not support thinking"}"#),
            (200, #"{"message":{"content":"fine"},"done":true}"#),
        ])
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        let out = try await collect(try await client.chat(system: "s", user: "u", model: "gemma2:9b", images: []))
        #expect(out == "fine")
        #expect(server.requests.count == 2)
        #expect(server.requests.last?.json["think"] == nil)
    }

    /// A model known to ignore "don't think" is simply not asked — that way
    /// Ollama keeps its reasoning apart from the answer.
    @Test func modelsThatIgnoreDontThinkAreNotAsked() async throws {
        let server = StubServer()
        server.respond(#"{"message":{"content":"ok"},"done":true}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session, alwaysThink: ["qwen3:4b"])
        _ = try await collect(try await client.chat(system: "s", user: "u", model: "qwen3:4b", images: []))
        _ = try await collect(try await client.chat(system: "s", user: "u", model: "qwen3.5:4b", images: []))
        #expect(server.requests[0].json["think"] == nil)
        #expect(server.requests[1].json["think"] as? Bool == false)
    }

    /// A local failure is a real failure (out of memory, bad model file):
    /// asking again straight away only makes the user wait longer.
    @Test func localErrorsAreNotRetried() async {
        let server = StubServer()
        server.respond(status: 500, #"{"error":"llama runner process has terminated"}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.api(status: 500, message: "llama runner process has terminated")) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        }
        #expect(server.requests.count == 1)
    }

    /// Real Ollama explains a 404; the model name must still be recoverable so
    /// the app can switch to an installed one.
    @Test func notFoundWithAnExplanationStillNamesTheModel() async {
        let server = StubServer()
        server.respond(status: 404, #"{"error":"model 'claude-opus-4-8' not found"}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        do {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "claude-opus-4-8", images: []))
            Issue.record("expected the request to fail")
        } catch {
            #expect((error as? LLMError)?.unusableModel == "claude-opus-4-8")
            #expect(ErrorPresenter.message(for: error, provider: .ollama, model: "claude-opus-4-8").contains("ollama pull"))
        }
    }

    @Test func unreachableServerMeansOllamaIsNotRunning() async {
        let server = StubServer()
        server.fail(.cannotConnectToHost)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.notRunning) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        }
    }

    @Test func errorInsideTheStreamIsThrown() async {
        let server = StubServer()
        server.respond("""
        {"message":{"content":"par"},"done":false}
        {"error":"an error was encountered while running the model"}
        """)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        await #expect(throws: LLMError.api(status: 500, message: "an error was encountered while running the model")) {
            _ = try await collect(try await client.chat(system: "s", user: "u", model: "m", images: []))
        }
    }

    /// Loading the model ahead of the first question: a chat request that
    /// names the model and asks nothing.
    @Test func preloadAsksForTheModelWithoutAskingAnything() async throws {
        let server = StubServer()
        server.respond(#"{"model":"qwen3:4b","message":{"role":"assistant","content":""},"done":true,"done_reason":"load"}"#)
        await OllamaClient(baseURL: server.baseURL, session: server.session).preload(model: "qwen3:4b")

        let request = try #require(server.requests.first)
        #expect(server.requests.count == 1)
        #expect(request.url.path == "/api/chat")
        #expect(request.json["model"] as? String == "qwen3:4b")
        #expect((request.json["messages"] as? [Any])?.isEmpty == true)
    }

    @Test func preloadingAModelThatIsNotThereIsHarmless() async {
        let missing = StubServer()
        missing.respond(status: 404, #"{"error":"model 'ghost' not found"}"#)
        await OllamaClient(baseURL: missing.baseURL, session: missing.session).preload(model: "ghost")

        let offline = StubServer()
        offline.fail(.cannotConnectToHost)
        await OllamaClient(baseURL: offline.baseURL, session: offline.session).preload(model: "qwen3:4b")
    }

    @Test func imagesAreSentBase64Encoded() async throws {
        let server = StubServer()
        server.respond(#"{"message":{"content":"ok"},"done":true}"#)
        let client = OllamaClient(baseURL: server.baseURL, session: server.session)
        _ = try await collect(try await client.chat(system: "s", user: "u", model: "llava", images: [Data([1, 2, 3])]))
        let messages = server.requests.first?.json["messages"] as? [[String: Any]]
        #expect(messages?.last?["images"] as? [String] == ["AQID"])
    }
}

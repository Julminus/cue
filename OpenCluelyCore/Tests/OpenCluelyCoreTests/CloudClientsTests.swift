import Testing
import Foundation
@testable import OpenCluelyCore

struct GeminiClientTests {
    private func client(_ server: StubServer, key: String = "test-key") -> GeminiClient {
        GeminiClient(apiKey: key, session: server.session, baseURL: server.baseURL.appendingPathComponent("v1beta"))
    }

    @Test func streamsTextPartsInOrder() async throws {
        let server = StubServer()
        server.respond("""
        data: {"candidates":[{"content":{"parts":[{"text":"A hash map"}],"role":"model"}}]}

        data: {"candidates":[{"content":{"parts":[{"text":" stores key-value pairs."}],"role":"model"},"finishReason":"STOP"}]}

        """)
        let out = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: []))
        #expect(out == "A hash map stores key-value pairs.")
    }

    @Test func requestUsesStreamingEndpointAndKeepsKeyOutOfTheURL() async throws {
        let server = StubServer()
        server.respond(#"data: {"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}"#)
        _ = try await collect(try await client(server).chat(system: "be brief", user: "hello", model: "gemini-2.5-flash", images: []))

        let request = try #require(server.requests.first)
        #expect(request.url.path == "/v1beta/models/gemini-2.5-flash:streamGenerateContent")
        #expect(request.url.query == "alt=sse")
        #expect(!request.url.absoluteString.contains("test-key"))
        #expect(request.headers["x-goog-api-key"] == "test-key")

        let system = request.json["systemInstruction"] as? [String: Any]
        #expect((system?["parts"] as? [[String: Any]])?.first?["text"] as? String == "be brief")
    }

    @Test func acceptsAFullModelResourceName() async throws {
        let server = StubServer()
        server.respond(#"data: {"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}"#)
        _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "models/gemini-2.5-flash", images: []))
        #expect(server.requests.first?.url.path == "/v1beta/models/gemini-2.5-flash:streamGenerateContent")
    }

    /// The exact failure this app used to hit: an Ollama model name sent to Gemini.
    @Test func unknownModelIsReportedAsMissing() async {
        let server = StubServer()
        server.respond(status: 404, #"{"error":{"code":404,"message":"models/qwen3:4b is not found for API version v1beta, or is not supported for generateContent.","status":"NOT_FOUND"}}"#)
        await #expect(throws: LLMError.modelUnavailable(
            model: "qwen3:4b",
            detail: "models/qwen3:4b is not found for API version v1beta, or is not supported for generateContent.")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "qwen3:4b", images: []))
        }
    }

    /// Providers retire models. Their message says what to use instead, so it
    /// must reach the user rather than being flattened into "no such model".
    @Test func retiredModelKeepsTheProvidersAdvice() async {
        let server = StubServer()
        let advice = "This model models/gemini-2.5-flash is no longer available to new users. Please update your code to use models/gemini-3.8-flash for the latest features and improvements."
        server.respond(status: 404, #"{"error":{"code":404,"message":"\#(advice)","status":"NOT_FOUND"}}"#)
        do {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: []))
            Issue.record("expected the request to fail")
        } catch {
            #expect(error as? LLMError == .modelUnavailable(model: "gemini-2.5-flash", detail: advice))
            let shown = ErrorPresenter.message(for: error, provider: .gemini, model: "gemini-2.5-flash")
            #expect(shown.contains("gemini-3.8-flash"))
            #expect(shown.contains("model menu"))
        }
    }

    /// "Experiencing high demand" usually clears within a moment.
    @Test func overloadedIsRetriedOnce() async throws {
        let server = StubServer()
        server.respond(sequence: [
            (503, #"{"error":{"code":503,"message":"This model is currently experiencing high demand.","status":"UNAVAILABLE"}}"#),
            (200, #"data: {"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}"#),
        ])
        let out = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-3.8-flash", images: []))
        #expect(out == "ok")
        #expect(server.requests.count == 2)
    }

    @Test func stillOverloadedAfterTheRetryIsReported() async {
        let server = StubServer()
        server.respond(status: 503, #"{"error":{"code":503,"message":"This model is currently experiencing high demand.","status":"UNAVAILABLE"}}"#)
        await #expect(throws: LLMError.api(status: 503, message: "This model is currently experiencing high demand.")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-3.8-flash", images: []))
        }
        #expect(server.requests.count == 2)
    }

    @Test func rejectedKeyCarriesTheProvidersExplanation() async {
        let server = StubServer()
        server.respond(status: 400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT"}}"#)
        await #expect(throws: LLMError.api(status: 400, message: "API key not valid. Please pass a valid API key.")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: []))
        }
    }

    @Test func missingKeyFailsBeforeAnyRequest() async {
        let server = StubServer()
        await #expect(throws: LLMError.missingAPIKey) {
            _ = try await client(server, key: "").chat(system: "s", user: "u", model: "gemini-2.5-flash", images: [])
        }
        #expect(server.requests.isEmpty)
    }

    @Test func reasoningSummariesAreSkipped() async throws {
        let server = StubServer()
        server.respond("""
        data: {"candidates":[{"content":{"parts":[{"text":"Let me think about hashing…","thought":true}]}}]}
        data: {"candidates":[{"content":{"parts":[{"text":"Use a dictionary."}]},"finishReason":"STOP"}]}
        """)
        let out = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: []))
        #expect(out == "Use a dictionary.")
    }

    @Test func blockedPromptExplainsWhyThereIsNoText() async {
        let server = StubServer()
        server.respond(#"data: {"promptFeedback":{"blockReason":"SAFETY"}}"#)
        await #expect(throws: LLMError.emptyResponse(reason: "prompt blocked: SAFETY")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: []))
        }
    }

    @Test func imagesAreLabelledWithTheirRealFormat() async throws {
        let server = StubServer()
        server.respond(#"data: {"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}"#)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gemini-2.5-flash", images: [jpeg]))

        let contents = server.requests.first?.json["contents"] as? [[String: Any]]
        let parts = contents?.first?["parts"] as? [[String: Any]]
        let inline = parts?.last?["inline_data"] as? [String: Any]
        #expect(inline?["mime_type"] as? String == "image/jpeg")
    }
}

struct OpenAIClientTests {
    private func client(_ server: StubServer) -> OpenAIClient {
        OpenAIClient(apiKey: "sk-test", session: server.session, baseURL: server.baseURL.appendingPathComponent("v1"))
    }

    @Test func streamsDeltasAndIgnoresTheDoneSentinel() async throws {
        let server = StubServer()
        server.respond("""
        data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}

        data: {"choices":[{"index":0,"delta":{"content":"Binary"}}]}

        data: {"choices":[{"index":0,"delta":{"content":" search"}}]}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """)
        let out = try await collect(try await client(server).chat(system: "s", user: "u", model: "gpt-5", images: []))
        #expect(out == "Binary search")

        let request = try #require(server.requests.first)
        #expect(request.url.path == "/v1/chat/completions")
        #expect(request.headers["Authorization"] == "Bearer sk-test")
        #expect(request.json["stream"] as? Bool == true)
    }

    @Test func invalidKeyCarriesTheProvidersExplanation() async {
        let server = StubServer()
        server.respond(status: 401, #"{"error":{"message":"Incorrect API key provided.","type":"invalid_request_error","code":"invalid_api_key"}}"#)
        await #expect(throws: LLMError.api(status: 401, message: "Incorrect API key provided.")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gpt-5", images: []))
        }
    }

    @Test func cutOffWithoutTextIsAnEmptyResponse() async {
        let server = StubServer()
        server.respond(#"data: {"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}"#)
        await #expect(throws: LLMError.emptyResponse(reason: "stopped: length")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "gpt-5", images: []))
        }
    }
}

struct AnthropicClientTests {
    private func client(_ server: StubServer) -> AnthropicClient {
        AnthropicClient(apiKey: "sk-ant-test", session: server.session, baseURL: server.baseURL.appendingPathComponent("v1"))
    }

    @Test func streamsTextDeltas() async throws {
        let server = StubServer()
        server.respond("""
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[]}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Use two"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" pointers."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":6}}

        event: message_stop
        data: {"type":"message_stop"}

        """)
        let out = try await collect(try await client(server).chat(system: "sys", user: "u", model: "claude-opus-4-8", images: []))
        #expect(out == "Use two pointers.")

        let request = try #require(server.requests.first)
        #expect(request.url.path == "/v1/messages")
        #expect(request.headers["x-api-key"] == "sk-ant-test")
        #expect(request.headers["anthropic-version"] == "2023-06-01")
        #expect(request.json["stream"] as? Bool == true)
        #expect(request.json["system"] as? String == "sys")
    }

    /// Reasoning arrives as thinking deltas; only text deltas are the answer.
    @Test func thinkingDeltasAreNotPartOfTheAnswer() async throws {
        let server = StubServer()
        server.respond("""
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Considering…"}}
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"42"}}
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}
        """)
        let out = try await collect(try await client(server).chat(system: "s", user: "u", model: "claude-opus-4-8", images: []))
        #expect(out == "42")
    }

    @Test func unknownModelIsReportedAsMissing() async {
        let server = StubServer()
        server.respond(status: 404, #"{"type":"error","error":{"type":"not_found_error","message":"model: claude-nope"}}"#)
        await #expect(throws: LLMError.modelUnavailable(model: "claude-nope", detail: "model: claude-nope")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "claude-nope", images: []))
        }
    }

    @Test func errorEventInsideTheStreamIsThrown() async {
        let server = StubServer()
        server.respond("""
        event: error
        data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
        """)
        await #expect(throws: LLMError.api(status: 500, message: "Overloaded")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "claude-opus-4-8", images: []))
        }
    }

    @Test func refusalIsExplainedRatherThanShownAsNothing() async {
        let server = StubServer()
        server.respond(#"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#)
        await #expect(throws: LLMError.emptyResponse(reason: "the model declined this request")) {
            _ = try await collect(try await client(server).chat(system: "s", user: "u", model: "claude-opus-4-8", images: []))
        }
    }
}

struct ImageFormatTests {
    @Test func recognisesCommonFormats() {
        #expect(ImageFormat.mimeType(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])) == "image/png")
        #expect(ImageFormat.mimeType(of: Data([0xFF, 0xD8, 0xFF, 0xE1])) == "image/jpeg")
        #expect(ImageFormat.mimeType(of: Data("GIF89a".utf8)) == "image/gif")
        #expect(ImageFormat.mimeType(of: Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)) == "image/webp")
    }

    @Test func unknownBytesFallBackToPNG() {
        #expect(ImageFormat.mimeType(of: Data([1, 2, 3])) == "image/png")
        #expect(ImageFormat.mimeType(of: Data()) == "image/png")
    }
}

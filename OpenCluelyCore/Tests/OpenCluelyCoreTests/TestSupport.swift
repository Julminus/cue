import Foundation
@testable import OpenCluelyCore

// MARK: - HTTP stub

/// Serves canned responses to URLSession, keyed by request host, and records
/// what was sent. Every test uses its own made-up host, so tests can run in
/// parallel without sharing state.
final class StubURLProtocol: URLProtocol {
    struct Response {
        var status = 200
        var body = Data()
        var error: URLError?
    }

    struct Recorded {
        let url: URL
        let headers: [String: String]
        let body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: [Response]] = [:]
    nonisolated(unsafe) private static var recorded: [String: [Recorded]] = [:]

    /// Queue responses for `host`; the last one repeats once the queue runs out.
    static func stub(_ host: String, _ queue: [Response]) {
        lock.lock(); defer { lock.unlock() }
        responses[host] = queue
    }

    static func requests(to host: String) -> [Recorded] {
        lock.lock(); defer { lock.unlock() }
        return recorded[host] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let body = Self.readBody(of: request)

        Self.lock.lock()
        Self.recorded[host, default: []].append(
            Recorded(url: request.url!, headers: request.allHTTPHeaderFields ?? [:], body: body))
        var queue = Self.responses[host] ?? [Response()]
        let response = queue.count > 1 ? queue.removeFirst() : queue[0]
        Self.responses[host] = queue
        Self.lock.unlock()

        if let error = response.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status,
                                   httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a URLProtocol the body as a stream, not as `httpBody`.
    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// A unique fake host plus a session wired to the stub.
struct StubServer {
    let host = "stub-\(UUID().uuidString.lowercased()).test"
    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    var baseURL: URL { URL(string: "http://\(host)")! }

    func respond(status: Int = 200, _ body: String = "") {
        StubURLProtocol.stub(host, [.init(status: status, body: Data(body.utf8))])
    }

    /// Answer successive requests with successive responses.
    func respond(sequence: [(status: Int, body: String)]) {
        StubURLProtocol.stub(host, sequence.map { .init(status: $0.status, body: Data($0.body.utf8)) })
    }

    func fail(_ code: URLError.Code) {
        StubURLProtocol.stub(host, [.init(error: URLError(code))])
    }

    var requests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(to: host) }
}

/// Drain a token stream into one string.
func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> String {
    var out = ""
    for try await token in stream { out += token }
    return out
}

// MARK: - Synthetic audio

enum TestAudio {
    static let rate = 16_000

    static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(rate)))
    }

    /// A steady tone standing in for speech. The default amplitude is well
    /// above the segmenter's "always speech" level.
    static func tone(_ seconds: Double, amplitude: Float = 0.2, frequency: Double = 220) -> [Float] {
        (0 ..< Int(seconds * Double(rate))).map {
            amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / Double(rate)))
        }
    }

    /// Deterministic white noise in [-amplitude, amplitude], standing in for room noise.
    static func noise(_ seconds: Double, amplitude: Float, seed: UInt64 = 42) -> [Float] {
        var state = seed
        return (0 ..< Int(seconds * Double(rate))).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(state >> 40) / Float(1 << 24)      // 0…1
            return (unit * 2 - 1) * amplitude
        }
    }

    static func seconds(_ samples: [Float]) -> Double { Double(samples.count) / Double(rate) }

    /// Element-wise sum of two signals (the longer one sets the length).
    static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = a.count >= b.count ? a : b
        let other = a.count >= b.count ? b : a
        for index in other.indices { out[index] += other[index] }
        return out
    }
}

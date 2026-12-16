//
//  GatewayStub.swift
//  muesliTests
//
//  A fake gateway behind URLProtocol. Swift Testing runs tests in parallel,
//  so every test talks to its own made-up host and the stub keeps one
//  script and one request log per host.
//

import Foundation
@testable import muesli

nonisolated final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var transportError: URLError.Code?

        static func json(_ status: Int, _ json: String, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: Data(json.utf8))
        }
        static func offline() -> Reply { Reply(transportError: .notConnectedToInternet) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [String: [Reply]] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    /// Replies are served in order; the last one repeats forever.
    static func script(host: String, _ replies: [Reply]) {
        lock.withLock { scripts[host] = replies }
    }

    static func requests(host: String) -> [URLRequest] {
        lock.withLock { log[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let host = request.url?.host() ?? ""
        let reply: Reply? = Self.lock.withLock {
            Self.log[host, default: []].append(request)
            guard var queue = Self.scripts[host], !queue.isEmpty else { return nil }
            let next = queue[0]
            if queue.count > 1 {
                queue.removeFirst()
                Self.scripts[host] = queue
            }
            return next
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        if let code = reply.transportError {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Records the backoff the client asked for instead of waiting it out.
nonisolated final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    var delays: [TimeInterval] { lock.withLock { recorded } }
    func sleep(_ seconds: TimeInterval) { lock.withLock { recorded.append(seconds) } }
}

nonisolated struct FakeGateway {
    let host = "gw-\(UUID().uuidString.lowercased()).test"
    let sleeps = SleepRecorder()
    let client: GatewayClient
    var config: GatewayConfig { GatewayConfig(urlString: "https://\(host)", apiKey: "test-key")! }

    init(_ replies: [StubURLProtocol.Reply]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let sleeps = self.sleeps
        client = GatewayClient(session: URLSession(configuration: configuration),
                               sleep: { sleeps.sleep($0) })
        StubURLProtocol.script(host: host, replies)
    }

    func script(_ replies: [StubURLProtocol.Reply]) { StubURLProtocol.script(host: host, replies) }
    var requests: [URLRequest] { StubURLProtocol.requests(host: host) }

    static let okBody = """
        {"text":"First sentence. Second one.","sentences":[
          {"text":" First sentence. ","start":0.48,"end":2.91},
          {"text":"   ","start":2.95,"end":3.0},
          {"text":"Second one.","start":3.2,"end":5.75}],
         "duration":29.7,"model":"parakeet-tdt-0.6b-v3"}
        """
    static let wav = WAVEncoder.mono16([Float](repeating: 0.1, count: 1_600))
}

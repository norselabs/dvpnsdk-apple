//
//  DirectFirstTransportTests.swift
//  DVPNSDK
//

@testable import DVPNSDK
import Foundation
import Synchronization
import Testing

/// `DirectFirstTransport`: the host first, the fallback only for a send that never reached it. The host is a loopback
/// server, as only a real connection shows what left, or a stub that never answers, for a connection that never comes
/// up. Serial, as a test waits for its own send to reach the stub.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DirectFirstTransportTests {
    struct Target: APITarget {
        var method = HTTPMethod.post
        var payload = RequestPayload.json(["code": "value"])
        var isSentAtMostOnce = true
        var path: String { "session" }
    }

    /// The fallback: the requests it got, each answered 200.
    private final class Fallback: APITransport {
        private let requests = Mutex<[APIRequest]>([])
        var sent: [APIRequest] { requests.withLock { $0 } }

        func send(_ request: APIRequest, headers _: [String: String]) async throws -> APIResponse {
            requests.withLock { $0.append(request) }
            return APIResponse(status: 200, body: Data(#"{"origin":"fallback"}"#.utf8), sentToken: nil)
        }

        func refreshEndpoint() async {}
    }

    private static let ok = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"

    private func transport(
        host: URL,
        fallback: Fallback,
        clock: any Clock<Duration> = ContinuousClock(),
        neverAnswers: Bool = false
    ) -> DirectFirstTransport {
        // The shared session and a fresh connection's alike: the stub, or real connections.
        let configuration: @Sendable () -> URLSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            if neverAnswers { configuration.protocolClasses = [NeverAnswering.self] }
            return configuration
        }
        return DirectFirstTransport(
            configuration: BackendConfiguration(backendURL: host),
            sessionConfiguration: configuration(),
            freshSessionConfiguration: configuration,
            fallback: fallback,
            connectLimit: 5,
            clock: clock
        )
    }

    // MARK: The host answers

    /// The host's answer is the request's, a server error's too; the fallback never has the request.
    @Test(arguments: [(ok, 200), ("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 2\r\n\r\n{}", 502)])
    func theHostsAnswerIsTheRequests(answer: String, status: Int) async throws {
        let server = try LoopbackServer(answerStart: answer)
        defer { server.stop() }
        let fallback = Fallback()
        let transport = try await transport(host: server.start(), fallback: fallback)

        let response = try await transport.send(APIRequest(target: Target(), timeoutInterval: 15), headers: [:])

        #expect(response.status == status)
        #expect(server.requestCount == 1)
        #expect(fallback.sent.isEmpty)
    }

    // MARK: The host never reached

    /// A host whose connection never comes up (its port refuses) hands the request to the fallback, a request sent at
    /// most once too, with what is left of its timeout.
    @Test
    func aHostThatNeverComesUpHandsTheRequestToTheFallback() async throws {
        let server = try LoopbackServer()
        let host = try await server.start()
        server.stop()
        // The port refuses from now on.
        try await Task.sleep(for: .milliseconds(100))
        let fallback = Fallback()

        let response = try await transport(host: host, fallback: fallback).send(APIRequest(target: Target(), timeoutInterval: 15), headers: [:])

        #expect(response.status == 200)
        #expect(fallback.sent.count == 1)
        #expect(fallback.sent.first?.target.path == "session")
        #expect(fallback.sent.first.map { $0.timeoutInterval <= 15 && $0.timeoutInterval > 0 } == true)
    }

    /// A host that has not started on the request when the connect limit ends, its connection still coming up, is
    /// stopped, and the request goes to the fallback with the time left: 55 s of 60. The request's own timeout is longer
    /// than the suite's limit, so only the stop ends the send.
    @Test
    func aHostSilentPastTheConnectLimitHandsTheRequestToTheFallback() async throws {
        let clock = ManualClock()
        let fallback = Fallback()
        let transport = transport(host: try #require(URL(string: "https://direct.test")), fallback: fallback, clock: clock, neverAnswers: true)

        let starts = NeverAnswering.starts.withLock { $0 }

        let sending = Task { try await transport.send(APIRequest(target: Target(), timeoutInterval: 60), headers: [:]) }
        // The send is under way, its connection still coming up, before the limit ends.
        try await eventually { clock.sleepers == 1 && NeverAnswering.starts.withLock { $0 } > starts }
        clock.advance(by: .seconds(5))

        #expect(try await sending.value.status == 200)
        #expect(fallback.sent.map(\.timeoutInterval) == [55])
    }

    // MARK: The host reached

    /// A request that reached the host, which then dropped it unanswered, is never sent again: the host may be acting
    /// on it. With a body or without one.
    @Test(arguments: [RequestPayload.json(["code": "value"]), .none])
    func aRequestThatReachedTheHostIsNotSentAgain(payload: RequestPayload) async throws {
        let server = try LoopbackServer()
        let fallback = Fallback()
        let transport = try await transport(host: server.start(), fallback: fallback)

        let sending = Task { try await transport.send(APIRequest(target: Target(payload: payload), timeoutInterval: 15), headers: [:]) }
        try await eventually { server.requestCount == 1 }
        server.stop()

        await #expect(throws: APIError.self) { try await sending.value }
        #expect(fallback.sent.isEmpty)
    }

    /// A host that took the body keeps the request past the connect limit: it is not stopped, and its failure is the
    /// request's.
    @Test
    func aHostThatTookTheBodyKeepsTheRequestPastTheConnectLimit() async throws {
        let server = try LoopbackServer()
        let clock = ManualClock()
        let fallback = Fallback()
        let transport = try await transport(host: server.start(), fallback: fallback, clock: clock)

        let sending = Task { try await transport.send(APIRequest(target: Target(), timeoutInterval: 15), headers: [:]) }
        try await eventually { server.requestCount == 1 && clock.sleepers == 1 }
        clock.advance(by: .seconds(5))
        // Time for a wrong stop to show.
        try await Task.sleep(for: .milliseconds(100))
        server.stop()

        // The host's own failure, not the stop's timeout.
        let error = await #expect(throws: APIError.self) { try await sending.value }
        #expect(error != .unreachable(.timedOut))
        #expect(fallback.sent.isEmpty)
    }

    /// A request without a body that reached the host shows no start before its answer: one still silent when the
    /// limit ends is stopped, and ends as a timeout, as the host may be acting on it. The fallback never has it.
    @Test
    func aRequestWithoutABodyStillSilentAtTheLimitEndsAsATimeout() async throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        let clock = ManualClock()
        let fallback = Fallback()
        let transport = try await transport(host: server.start(), fallback: fallback, clock: clock)

        let sending = Task { try await transport.send(APIRequest(target: Target(payload: .none), timeoutInterval: 60), headers: [:]) }
        try await eventually { server.requestCount == 1 && clock.sleepers == 1 }
        clock.advance(by: .seconds(5))

        await #expect(throws: APIError.unreachable(.timedOut)) { try await sending.value }
        #expect(fallback.sent.isEmpty)
    }

    /// A request sent at most once goes over a fresh connection each time, so a pooled one the server already closed
    /// cannot take its first bytes and fail it; any other only when it asks.
    @Test
    func aRequestSentAtMostOnceUsesAFreshConnection() {
        #expect(APIRequest(target: Target()).usesFreshConnection)
        #expect(!APIRequest(target: Target(isSentAtMostOnce: false)).usesFreshConnection)
        #expect(APIRequest(target: Target(isSentAtMostOnce: false), requiresFreshConnection: true).usesFreshConnection)
    }

    /// A GET that reached the host and failed goes to the fallback: it is safe to repeat. Not one sent at most once.
    @Test(arguments: [false, true])
    func aGETThatReachedTheHostGoesToTheFallbackUnlessSentAtMostOnce(isSentAtMostOnce: Bool) async throws {
        let server = try LoopbackServer()
        let fallback = Fallback()
        let transport = try await transport(host: server.start(), fallback: fallback)
        let target = Target(method: .get, payload: .none, isSentAtMostOnce: isSentAtMostOnce)

        let sending = Task { try await transport.send(APIRequest(target: target, timeoutInterval: 15), headers: [:]) }
        try await eventually { server.requestCount == 1 }
        server.stop()

        _ = await sending.result
        #expect(fallback.sent.count == (isSentAtMostOnce ? 0 : 1))
    }

    // MARK: Cancellation

    /// A cancelled caller asks no fallback.
    @Test
    func aCancelledRequestAsksNoFallback() async throws {
        let clock = ManualClock()
        let fallback = Fallback()
        let transport = transport(host: try #require(URL(string: "https://direct.test")), fallback: fallback, clock: clock, neverAnswers: true)

        let sending = Task { try await transport.send(APIRequest(target: Target(), timeoutInterval: 15), headers: [:]) }
        try await eventually { clock.sleepers == 1 }
        sending.cancel()

        await #expect(throws: CancellationError.self) { try await sending.value }
        #expect(fallback.sent.isEmpty)
    }
}

// MARK: - Stub

/// A host whose connection never comes up: no answer, nothing sent, until the request is stopped. `starts` counts the
/// sends that reached it, for a test to wait for one.
/// `@unchecked` because URLProtocol is not Sendable; its only state is the locked count.
private final class NeverAnswering: URLProtocol, @unchecked Sendable {
    static let starts = Mutex(0)

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.starts.withLock { $0 += 1 } }
    override func stopLoading() {}
}

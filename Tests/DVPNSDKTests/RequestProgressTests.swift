//
//  RequestProgressTests.swift
//  DVPNSDK
//

@testable import DVPNSDK
import Foundation
import Synchronization
import Testing

/// `RequestProgress` over real connections to a loopback server, as URLSession reports a body sent or an answer begun
/// only over one, and its stop.
@Suite(.timeLimit(.minutes(1)))
struct RequestProgressTests {
    /// A server that took the request's body, or began its answer, has started on the request, and the start says which.
    @Test(arguments: [
        ("POST", Data(#"{"name":"value"}"#.utf8) as Data?, "", RequestProgress.Start.body),
        ("GET", nil as Data?, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{", RequestProgress.Start.answer),
    ])
    func aBodyTakenOrAnAnswerBegunIsAStart(method: String, body: Data?, answerStart: String, expected: RequestProgress.Start) async throws {
        let server = try LoopbackServer(answerStart: answerStart)
        let progress = RequestProgress()
        let task = try await send(method: method, body: body, to: server.start(), watchedBy: progress)
        defer {
            task.cancel()
            server.stop()
        }

        try await eventually { progress.start == expected }
        #expect(progress.hasStarted)
    }

    /// A server that has a request without a body and says nothing has not started on it, as far as the client can see.
    @Test(arguments: ["GET", "POST"])
    func aSilentServerShowsNoStart(method: String) async throws {
        let server = try LoopbackServer()
        let progress = RequestProgress()
        let task = try await send(method: method, body: nil, to: server.start(), watchedBy: progress)
        defer {
            task.cancel()
            server.stop()
        }

        try await eventually { server.requestCount == 1 }
        #expect(!progress.hasStarted)
    }

    /// A request with no body that reached a server which then failed it, answering nothing, may have left: the server
    /// had its request line and headers, which `start` cannot see. URLSession's metrics say so before the send ends.
    @Test
    func aRequestThatReachedTheServerMayHaveLeftWithNoStart() async throws {
        let server = try LoopbackServer()
        let progress = RequestProgress()
        let task = try await send(method: "POST", body: nil, to: server.start(), watchedBy: progress)
        try await eventually { server.requestCount == 1 }

        server.stop()
        _ = await task.result
        #expect(!progress.hasStarted)
        #expect(progress.mayHaveLeft)
    }

    /// A send whose connection never came up has not left, as soon as it ends: what lets a request with a body go to
    /// another endpoint.
    @Test
    func aSendWhoseConnectionNeverCameUpHasNotLeft() async throws {
        let server = try LoopbackServer()
        let url = try await server.start()
        server.stop()
        // The port refuses from now on.
        try await Task.sleep(for: .milliseconds(100))
        let progress = RequestProgress()

        let result = await send(method: "POST", body: Data(#"{"name":"value"}"#.utf8), to: url, watchedBy: progress).result
        #expect(throws: URLError.self) { try result.get() }
        #expect(!progress.mayHaveLeft)
    }

    /// A stop stops the send's connection, also one attached after it.
    @Test
    func aStopStopsTheSendsConnection() {
        let progress = RequestProgress()
        let stopped = Mutex(0)
        progress.attach { stopped.withLock { $0 += 1 } }
        #expect(!progress.isCancelled)

        progress.cancel()
        #expect(progress.isCancelled)
        #expect(stopped.withLock { $0 } == 1)
        progress.attach { stopped.withLock { $0 += 1 } }
        #expect(stopped.withLock { $0 } == 2)
    }

    /// A start the send marks itself, as an SNI mirror's does, counts, and an answer begun stays one.
    @Test
    func aMarkedStartCounts() {
        let progress = RequestProgress()
        #expect(!progress.hasStarted)
        progress.markStarted(.body)
        #expect(progress.start == .body)
        progress.markStarted(.answer)
        progress.markStarted(.body)
        #expect(progress.start == .answer)
    }

    /// A send stopped before it began is sent nothing: it ends at once, and the server never sees it.
    @Test
    func aSendStoppedBeforeItBeganIsNeverSent() async throws {
        let server = try LoopbackServer()
        let url = try await server.start()
        defer { server.stop() }
        let progress = RequestProgress()
        progress.cancel()

        await #expect(throws: CancellationError.self) {
            try await MirroredTransport.load(URLRequest(url: url), sentToken: nil, on: URLSession(configuration: .ephemeral), progress: progress)
        }
        // Time for a request to arrive, had one been sent.
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.requestCount == 0)
        #expect(!progress.mayHaveLeft)
    }

    private func send(method: String, body: Data?, to url: URL, watchedBy progress: RequestProgress) -> Task<Void, any Error> {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        return Task { _ = try await URLSession(configuration: .ephemeral).data(for: request, delegate: progress) }
    }
}

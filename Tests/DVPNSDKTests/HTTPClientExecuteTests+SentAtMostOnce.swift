//
//  HTTPClientExecuteTests+SentAtMostOnce.swift
//  DVPNSDK
//

@testable import DVPNSDK
import Foundation
import Testing

/// A request sent at most once (`APITarget.isSentAtMostOnce`) end to end, in the serialized suite the stub needs. The
/// endpoint that may have the request is a loopback server, as only a real connection shows what left.
extension HTTPClientExecuteTests {
    private static let once = Target(method: .post, payload: .json(["code": "value"]), isSentAtMostOnce: true)

    /// A request sent at most once that reached the primary, which then dropped it unanswered, ends with that failure:
    /// the mirror never has it.
    @Test
    func aRequestSentAtMostOnceThatReachedThePrimaryNeverGoesToTheMirror() async throws {
        let server = try LoopbackServer()
        let primary = try await server.start()
        StubProtocol.answers = ["mirror.test": .json(#"{"origin":"mirror"}"#)]
        let (client, _) = await makeClient(primary: primary, mirror: .regular(host: "mirror.test"))
        let request = APIRequest(target: Self.once, timeoutInterval: 30)

        let execution = Task { try await client.execute(request, as: Answer.self) }
        try await eventually { server.requestCount == 1 }
        server.stop()

        await #expect(throws: APIError.self) { try await execution.value }
        #expect(StubProtocol.requestedHosts.isEmpty)
    }

    /// A request sent at most once whose primary never came up (its port refuses) still goes to the mirror.
    @Test
    func aRequestSentAtMostOnceWhosePrimaryNeverCameUpGoesToTheMirror() async throws {
        let server = try LoopbackServer()
        let primary = try await server.start()
        server.stop()
        // The port refuses from now on.
        try await Task.sleep(for: .milliseconds(100))
        StubProtocol.answers = ["mirror.test": .json(#"{"origin":"mirror"}"#)]
        let (client, _) = await makeClient(primary: primary, mirror: .regular(host: "mirror.test"))

        let answer = try await client.execute(APIRequest(target: Self.once, timeoutInterval: 30), as: Answer.self)

        #expect(answer == Answer(origin: "mirror"))
        #expect(StubProtocol.requestedHosts == ["mirror.test"])
    }

    /// A mirror that dropped a request sent at most once after it reached it gives way to no other mirror: no mirror is
    /// looked up again (the mirror list, a loopback server, is never asked). Any other request looks one up, as before.
    /// The mirror is a loopback server on the primary's port, which keeps a mirror's port.
    @Test(arguments: [true, false])
    func aMirrorThatHadARequestSentAtMostOnceGivesWayToNoOther(isSentAtMostOnce: Bool) async throws {
        let mirror = try LoopbackServer()
        let port = try await mirror.start().port ?? 0
        let mirrorList = try LoopbackServer(answerStart: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n[]")
        let listURL = try await mirrorList.start()
        defer { mirrorList.stop() }
        StubProtocol.answers = ["primary.test": .failure(URLError(.cannotConnectToHost))]
        let resolver = MirrorResolver(
            bootstrap: MirrorsBootstrapService(urls: [listURL], timeout: 1),
            resolved: .regular(host: LoopbackServer.host),
            probe: { _ in false }
        )
        let primary = try #require(URL(string: "http://primary.test:\(port)"))
        let (client, _) = await makeClient(primary: primary, mirror: nil, resolver: resolver)
        var target = Self.once
        target.isSentAtMostOnce = isSentAtMostOnce

        let execution = Task { try await client.execute(APIRequest(target: target, timeoutInterval: 30), as: Answer.self) }
        try await eventually { mirror.requestCount == 1 }
        mirror.stop()

        await #expect(throws: (any Error).self) { try await execution.value }
        #expect(StubProtocol.requestedHosts == ["primary.test"])
        #expect(mirrorList.requestCount == (isSentAtMostOnce ? 0 : 1))
    }
}

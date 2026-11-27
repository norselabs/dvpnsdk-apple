//
//  DirectFirstTransport.swift
//  DVPNSDK
//

import Foundation
import OSLog

private let log = Logger.sdk(category: "http")

// MARK: - DirectFirstTransport

/// Sends each request to its configuration's `backendURL` first, and to a fallback transport, such as a
/// `MirroredTransport`, only when that send never reached the host. The host gets `connectLimit` to start on the
/// request (`RequestProgress`: to take its body or begin its answer); a send that has not started by then is stopped.
/// Once the send ended, one that never reached the host (`RequestProgress.mayHaveLeft`: its connection never came up,
/// or not in time) goes to the fallback; one that may have reached it ends with the host's failure, as the host may be
/// acting on it, unless the request is safe to repeat (`APIRequest.isSafeToRepeat`, a GET), which goes to the fallback
/// after any failure. The host's answer, whatever its status, is the request's. The fallback gets what is left of the
/// request's timeout. One log line per request sent to the host; the fallback logs its own.
public final class DirectFirstTransport: APITransport, Sendable {
    /// The host, and the device token its requests carry if it has a provider; its mirror settings are not used.
    private let configuration: BackendConfiguration
    private let fallback: any APITransport
    private let connectLimit: TimeInterval
    private let session: URLSession
    /// Configures the throwaway session of a request that needs a fresh connection.
    private let freshSessionConfiguration: @Sendable () -> URLSessionConfiguration
    /// The clock the connect limit and the time left run on; a test steps it.
    private let clock: any Clock<Duration>

    /// Requests go to `configuration.backendURL` first, then through `fallback`. `connectLimit` is how long the host
    /// gets to start on a request.
    public convenience init(configuration: BackendConfiguration, fallback: any APITransport, connectLimit: TimeInterval = 5) {
        self.init(
            configuration: configuration,
            sessionConfiguration: MirroredTransport.makeConfiguration(),
            fallback: fallback,
            connectLimit: connectLimit
        )
    }

    /// The seams the tests replace: the session's configuration and the clock.
    init(
        configuration: BackendConfiguration,
        sessionConfiguration: URLSessionConfiguration,
        freshSessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { MirroredTransport.makeConfiguration(ephemeral: true) },
        fallback: any APITransport,
        connectLimit: TimeInterval,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.configuration = configuration
        session = .refusingRedirects(configuration: sessionConfiguration)
        self.freshSessionConfiguration = freshSessionConfiguration
        self.fallback = fallback
        self.connectLimit = connectLimit
        self.clock = clock
    }

    public func send(_ request: APIRequest, headers: [String: String]) async throws -> APIResponse {
        let started = ContinuousClock.now
        let elapsed = clock.stopwatch()
        let target = "\(request.target.method.rawValue) \(request.target.loggedPath)"
        let progress = RequestProgress()
        // A request that cannot be built for the host fails here, not on the fallback.
        let urlRequest = try request.urlRequest(baseURL: configuration.backendURL)
        do {
            let response = try await sendDirect(request, as: urlRequest, headers: headers, progress: progress)
            let answer = response.isSuccess ? "\(response.status)" : MirroredTransport.describe(.answer(status: response.status, body: response.body))
            log.notice("\(target, privacy: .public) direct: \(answer, privacy: .public) in \(MirroredTransport.elapsed(since: started), privacy: .public)")
            return response
        } catch {
            // A cancelled caller asks no fallback.
            try Task.checkCancellation()
            // Only the connect limit stops the send.
            let isCutShort = progress.isCancelled
            let described = isCutShort ? "no start within \(connectLimit) s" : MirroredTransport.describeFailure(error)
            let took = MirroredTransport.elapsed(since: started)
            guard !progress.mayHaveLeft || request.isSafeToRepeat else {
                log.notice("\(target, privacy: .public) direct: \(described, privacy: .public) after \(took, privacy: .public), after it may have had the request — not sent again")
                throw isCutShort ? APIError.unreachable(.timedOut) : error
            }
            let left = request.timeoutInterval - Self.seconds(elapsed())
            let shownLeft = (left * 10).rounded() / 10
            log.notice("\(target, privacy: .public) direct: \(described, privacy: .public) after \(took, privacy: .public) — through the fallback, \(shownLeft) s left")
            guard left > 0 else { throw APIError.unreachable(.timedOut) }
            let rest = APIRequest(target: request.target, timeoutInterval: left, requiresFreshConnection: request.requiresFreshConnection)
            return try await fallback.send(rest, headers: headers)
        }
    }

    public func refreshEndpoint() async {
        await fallback.refreshEndpoint()
    }
}

private extension DirectFirstTransport {
    /// The host's answer, whatever its status, or why there is none: `APIError.unreachable`, or `CancellationError`
    /// for a send stopped at the connect limit (`progress.isCancelled`) or a cancelled caller.
    func sendDirect(
        _ request: APIRequest,
        as urlRequest: URLRequest,
        headers: [String: String],
        progress: RequestProgress
    ) async throws -> APIResponse {
        var urlRequest = urlRequest
        MirroredTransport.applyHeaders(headers, to: &urlRequest)
        let token = configuration.deviceTokenProvider?.deviceToken?.token
        if let token {
            urlRequest.setValue(token, forHTTPHeaderField: "x-device-token")
        }
        let fresh = request.usesFreshConnection
        let session = fresh ? .refusingRedirects(configuration: freshSessionConfiguration()) : session
        defer { if fresh { session.finishTasksAndInvalidate() } }
        let limitEnds = clock.sleep(endingIn: .seconds(connectLimit))
        let sent = urlRequest
        do {
            return try await withThrowingTaskGroup(of: APIResponse?.self) { group in
                group.addTask { try await MirroredTransport.load(sent, sentToken: token, on: session, progress: progress) }
                group.addTask {
                    try await limitEnds()
                    if !progress.hasStarted { progress.cancel() }
                    return nil
                }
                defer { group.cancelAll() }
                while let next = try await group.next() {
                    if let response = next { return response }
                }
                // Not reached: the send's end ends the loop.
                throw APIError.unreachable(.unknown)
            }
        } catch let HardFailure.answer(response) {
            return response
        } catch let HardFailure.error(error) {
            throw error
        }
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
    }
}

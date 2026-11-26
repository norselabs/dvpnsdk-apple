//
//  TunnelContainer.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNSDK
import Foundation
import NetworkExtension
import WireGuardKitTypes

// MARK: - Constants

private struct Constants {
    let maxActivationAttempts = 8
}

private let constants = Constants()

// MARK: - TunnelContainer

@MainActor
final class TunnelContainer {
    private(set) var name: String
    private(set) var isActivateOnDemandEnabled: Bool
    var tunnelProvider: any TunnelProfile

    var status: TunnelStatus {
        didSet {
            guard oldValue != status else { return }
            statusDidChange?(self)
            resolveWaiters(for: status)
        }
    }

    private(set) var activationAttemptId: String?

    /// Set by `TunnelsService` to be notified about status transitions.
    var statusDidChange: ((TunnelContainer) -> Void)?

    private struct Waiter {
        let terminal: Set<TunnelStatus>
        let continuation: CheckedContinuation<TunnelStatus?, Never>
        let timeout: Task<Void, Never>
    }

    private var waiters: [UUID: Waiter] = [:]
    private let clock: any Clock<Duration>

    /// `clock` drives the status-wait timeouts and the handshake poll; tests pass an immediate clock.
    init(tunnel: any TunnelProfile, clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
        name = tunnel.localizedDescription ?? "Unnamed"
        status = TunnelStatus(from: tunnel.connectionStatus)
        isActivateOnDemandEnabled = tunnel.isOnDemandEnabled
        tunnelProvider = tunnel
    }
}

// MARK: - Computed properties

extension TunnelContainer {
    var tunnelConfiguration: TunnelConfiguration? {
        tunnelProvider.tunnelConfiguration
    }

    /// The protocol descriptor matching the provider's bundle identifier, if the app declares it.
    var descriptor: TunnelProtocolDescriptor? {
        TunnelEnvironment.requiredConfiguration
            .descriptor(forProviderBundleID: tunnelProvider.provider?.providerBundleIdentifier)
    }

    var sessionStatus: NEVPNStatus {
        tunnelProvider.connectionStatus
    }
}

// MARK: - Public methods

extension TunnelContainer {
    /// Re-reads name, status and on-demand flag from the underlying provider.
    func refreshStatus() {
        name = tunnelProvider.localizedDescription ?? name
        isActivateOnDemandEnabled = tunnelProvider.isOnDemandEnabled
        status = TunnelStatus(from: tunnelProvider.connectionStatus)
    }

    /// Suspends until the connected tunnel can actually carry traffic.
    ///
    /// `.connected` only means the provider started: WireGuard-family engines still have to
    /// complete their first handshake before packets flow. This polls the provider's runtime
    /// configuration for `last_handshake_time_sec`. Proxy engines (Xray, Hysteria) are ready as
    /// soon as they are connected. Returns `false` if the tunnel is not connected or `timeout` elapses.
    func waitUntilReady(timeout: Duration) async -> Bool {
        if case .completed = await readiness(timeout: timeout) { return true }
        return false
    }

    /// Like `waitUntilReady(timeout:)`, counting only a WireGuard handshake made after `date`: after a network change,
    /// the tunnel carries traffic again once a handshake has gone through the new network.
    func waitUntilReady(since date: Date, timeout: Duration) async -> Bool {
        if case .completed = await readiness(since: date, timeout: timeout) { return true }
        return false
    }

    /// Outcome of waiting for the tunnel to carry traffic.
    enum Readiness: Sendable, Equatable {
        /// Ready (proxy engines immediately; WireGuard after the first handshake).
        case completed
        /// The runtime configuration was readable and reported no handshake before `timeout`.
        case timedOut
        /// The tunnel is not connected, or the extension never answered the runtime-configuration
        /// request, so the handshake cannot be observed at all (`reason` says why).
        case unavailable(reason: String)
    }

    /// Like `waitUntilReady`, but tells "no handshake" apart from "cannot observe the handshake".
    func readiness(timeout: Duration) async -> Readiness {
        await readiness(since: nil, timeout: timeout)
    }

    /// `readiness(timeout:)`, counting only a handshake made after `date` when one is given.
    func readiness(since date: Date?, timeout: Duration) async -> Readiness {
        guard status == .connected else { return .unavailable(reason: "tunnel status is \(status)") }
        switch descriptor?.readiness ?? .wireGuardHandshake {
        case .immediate:
            return .completed
        case .wireGuardHandshake:
            return await waitForWireGuardHandshake(since: date, timeout: timeout)
        }
    }

    /// Suspends until `status` becomes one of `terminal`, or `timeout` elapses (returns `nil`). With `endsOnCancel`, a
    /// cancel of the waiting task ends the wait too (`nil`): a start's wait does, a stop's runs to its end.
    func waitForStatus(in terminal: Set<TunnelStatus>, timeout: Duration, endsOnCancel: Bool = false) async -> TunnelStatus? {
        if terminal.contains(status) { return status }
        guard endsOnCancel else { return await waitWithoutCancel(in: terminal, timeout: timeout) }
        guard !Task.isCancelled else { return nil }

        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { [weak self, clock] in
                    try? await clock.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.resolve(waiter: id, with: nil)
                }
                waiters[id] = Waiter(terminal: terminal, continuation: continuation, timeout: timeoutTask)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(waiter: id, with: nil) }
        }
    }

    private func waitWithoutCancel(in terminal: Set<TunnelStatus>, timeout: Duration) async -> TunnelStatus? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let timeoutTask = Task { [weak self, clock] in
                try? await clock.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.resolve(waiter: id, with: nil)
            }
            waiters[id] = Waiter(terminal: terminal, continuation: continuation, timeout: timeoutTask)
        }
    }
}

// MARK: - Internal methods

extension TunnelContainer {
    func rename(_ newName: String) {
        name = newName
    }

    /// Asks the system to start the tunnel. Returns once `startTunnel(options:)` has been accepted;
    /// the actual `.connected` transition arrives through `status`.
    /// Re-enables a disabled provider and reloads a stale configuration, up to 8 attempts
    func startActivationAttempt() async throws(TunnelActivationError) {
        logger.debug("Starting activation attempt (tunnel: \(self.name, privacy: .public))")
        var lastError: Error?

        for _ in 0 ..< constants.maxActivationAttempts {
            // Ensure that no other tunnel can attempt activation until this tunnel is done trying
            status = .connecting

            guard tunnelProvider.isEnabled else {
                logger.debug("Tunnel is disabled. Re-enabling and saving")
                tunnelProvider.isEnabled = true
                do {
                    try await tunnelProvider.saveToPreferences()
                } catch {
                    logger.error("Error saving tunnel after re-enabling: \(error.logDescription, privacy: .public)")
                    status = .disconnected
                    throw .savingFailed(systemError: error)
                }
                lastError = NEVPNError(.configurationUnknown)
                continue
            }

            let attemptID = UUID().uuidString
            activationAttemptId = attemptID

            do {
                try tunnelProvider.startTunnel(activationAttemptID: attemptID)
                logger.debug("startActivation: Success")
                return
            } catch let error as NEVPNError
                where error.code == .configurationInvalid || error.code == .configurationStale
            {
                logger.debug("Configuration is stale or invalid. Reloading tunnel and retrying.")
                do {
                    try await tunnelProvider.loadFromPreferences()
                } catch {
                    logger.error("startActivation: Error reloading tunnel: \(error.logDescription, privacy: .public)")
                    status = .disconnected
                    throw .loadingFailed(systemError: error)
                }
                lastError = error
            } catch {
                logger.error("Failed to activate tunnel: \(error.logDescription, privacy: .public)")
                status = .disconnected
                throw .startingFailed(systemError: error)
            }
        }

        logger.error("Failed after \(constants.maxActivationAttempts) attempts. Giving up.")
        status = .disconnected
        throw .retryLimitReached(lastSystemError: lastError ?? NEVPNError(.configurationUnknown))
    }

    /// Tells the provider that the stop asked for next follows a failure (`ExtensionLogFile.failedStopNotice`), so that
    /// stop writes its log file, which a stop the app asks for otherwise does not. Does nothing while the tunnel is
    /// down. Waits for the answer at most `timeout`: a provider that is stuck or gone must not delay the stop.
    func announceFailedStop(timeout: Duration) async {
        guard status != .disconnected, tunnelProvider.hasProviderSession else { return }
        let provider = tunnelProvider
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = ResumeOnce(continuation)
            Task { @MainActor in
                _ = try? await provider.sendProviderMessage(ExtensionLogFile.failedStopNotice)
                resume()
            }
            Task { @MainActor [clock] in
                try? await clock.sleep(for: timeout)
                resume()
            }
        }
    }

    /// When the running provider's tunnel came up, by the provider's own wall clock (`TunnelStartDate`): nil while the
    /// tunnel is not connected, or when the provider gives none within `timeout` (one that predates the question, or a
    /// stuck one).
    func providerStartDate(timeout: Duration) async -> Date? {
        guard status == .connected, tunnelProvider.hasProviderSession else { return nil }
        let provider = tunnelProvider
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let resume = ResumeOnce(continuation)
            Task { @MainActor in
                resume(try? await provider.sendProviderMessage(TunnelStartDate.request))
            }
            Task { @MainActor [clock] in
                try? await clock.sleep(for: timeout)
                resume(nil)
            }
        }
        return TunnelStartDate.date(from: answer)
    }

    /// Asks the system to stop the tunnel. `.disconnected` arrives through `status`.
    func requestDeactivation() {
        logger.debug("requestDeactivation: Tunnel: \(self.name, privacy: .public)")
        switch sessionStatus {
        case .disconnected, .invalid:
            status = .disconnected
        default:
            tunnelProvider.stopTunnel()
            status = .disconnecting
        }
    }
}

// MARK: - Private methods

private extension TunnelContainer {
    func waitForWireGuardHandshake(since date: Date?, timeout: Duration) async -> Readiness {
        let hasTimeLeft = clock.timeLeft(for: timeout)
        var observedPending = false
        var lastReason = "never asked"
        while hasTimeLeft() {
            switch await probeHandshake(since: date) {
            case .completed:
                return .completed
            case .pending:
                observedPending = true
            case let .unavailable(reason):
                if reason != lastReason {
                    logger.info("Handshake not observable for '\(self.name, privacy: .public)': \(reason, privacy: .public)")
                }
                lastReason = reason
            }
            try? await clock.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return .unavailable(reason: "the wait was cancelled") }
            guard status == .connected else { return .unavailable(reason: "tunnel status is \(status)") }
        }
        if observedPending {
            logger.warning("WireGuard handshake not observed within \(timeout, privacy: .public) for '\(self.name, privacy: .public)'")
            return .timedOut
        }
        logger.warning("WireGuard handshake unobservable for '\(self.name, privacy: .public)': \(lastReason, privacy: .public)")
        return .unavailable(reason: lastReason)
    }

    /// Asks the WireGuard provider for its runtime configuration (`handleAppMessage` with `[0]`)
    /// and reads the peer's handshake state from it.
    func probeHandshake(since date: Date?) async -> HandshakeProbe {
        guard tunnelProvider.hasProviderSession else { return .unavailable("no provider session") }
        let response: Data?
        do {
            response = try await tunnelProvider.sendProviderMessage(Data([0]))
        } catch {
            return .unavailable("provider message failed: \(error.logDescription)")
        }
        guard let data = response, !data.isEmpty else { return .unavailable("extension returned no runtime configuration") }
        guard let configuration = String(data: data, encoding: .utf8) else { return .unavailable("runtime configuration is not UTF-8") }
        return Self.handshakeProbe(runtimeConfiguration: configuration, since: date)
    }

    func resolveWaiters(for status: TunnelStatus) {
        for (id, waiter) in waiters where waiter.terminal.contains(status) {
            resolve(waiter: id, with: status)
        }
    }

    func resolve(waiter id: UUID, with status: TunnelStatus?) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: status)
    }
}

// MARK: - Handshake probe

extension TunnelContainer {
    enum HandshakeProbe: Equatable {
        case completed
        case pending
        case unavailable(String)
    }

    /// Reads the peer's handshake state from UAPI `get=1` text. `rx_bytes > 0` counts as a handshake
    /// too: data can only be decrypted after one. A configuration that lists no peer is pending as well: it never
    /// carries traffic, so the wait runs out as for a peer that never answers.
    nonisolated static func handshakeProbe(runtimeConfiguration: String) -> HandshakeProbe {
        for line in runtimeConfiguration.split(separator: "\n") {
            for key in ["last_handshake_time_sec=", "rx_bytes="] where line.hasPrefix(key) {
                if (Int(line.dropFirst(key.count)) ?? 0) > 0 { return .completed }
            }
        }
        return .pending
    }

    /// Reads whether the peer's last handshake was made after `date` (`last_handshake_time_sec` and `_nsec`). Received
    /// bytes add up over the whole session, so they say nothing about a handshake since. Without a date, as
    /// `handshakeProbe(runtimeConfiguration:)`.
    nonisolated static func handshakeProbe(runtimeConfiguration: String, since date: Date?) -> HandshakeProbe {
        guard let date else { return handshakeProbe(runtimeConfiguration: runtimeConfiguration) }
        var seconds = 0
        var nanoseconds = 0
        for line in runtimeConfiguration.split(separator: "\n") {
            if line.hasPrefix("last_handshake_time_sec=") {
                seconds = Int(line.dropFirst("last_handshake_time_sec=".count)) ?? 0
            } else if line.hasPrefix("last_handshake_time_nsec=") {
                nanoseconds = Int(line.dropFirst("last_handshake_time_nsec=".count)) ?? 0
            }
        }
        guard seconds > 0 else { return .pending }
        let handshake = Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanoseconds) / 1_000_000_000)
        return handshake > date ? .completed : .pending
    }
}

// MARK: - Clock

private extension Clock where Duration == Swift.Duration {
    /// Measures `timeout` on this clock, the one the handshake polls sleep on: a test's immediate clock then
    /// ends the wait at once instead of spinning until the wall clock's deadline.
    func timeLeft(for timeout: Duration) -> () -> Bool {
        let deadline = now.advanced(by: timeout)
        return { now < deadline }
    }
}

// MARK: - ResumeOnce

/// Resumes its continuation the first time it is called, with that call's value; later calls do nothing.
@MainActor
private final class ResumeOnce<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func callAsFunction(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

extension ResumeOnce where Value == Void {
    func callAsFunction() {
        callAsFunction(())
    }
}

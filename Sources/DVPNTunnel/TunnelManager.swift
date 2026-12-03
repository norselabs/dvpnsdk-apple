//
//  TunnelManager.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNSDK
import DVPNWireGuardCore
import DVPNXRayCore
import Foundation
import Network
import WireGuardKitTypes

// MARK: - Constants

private struct Constants {
    let persistentKeepAlive = "25"
    let allowedIPs = "0.0.0.0/0"
}

private let constants = Constants()

// MARK: - TunnelManager

/// App-facing entry point of the tunnel layer.
///
/// All work happens on the main actor. The underlying `TunnelsService` is created lazily on first
/// use, so the manager can be constructed anywhere (e.g. as a global) and NetworkExtension is only
/// touched after `DVPNCore.bootstrap`.
@MainActor
public final class TunnelManager {
    private var tunnelModel = TunnelModel(tunnelConfiguration: nil)
    let storage: any TunnelSettingsProviding
    let configuration: DVPNCoreConfiguration

    private var service: TunnelsService?
    private var serviceCreation: Task<TunnelsService, any Error>?
    private var eventForwarding: Task<Void, Never>?
    let broadcaster = EventBroadcaster<TunnelEvent>(initial: .status(.disconnected))
    /// The start that holds its turn, which `stop()` ends; nil between starts.
    private var currentStart: StartTurn?
    /// How many `stop()` calls came so far: a start that a stop came after while it waited for its turn is stopped.
    private var stopCount = 0
    /// A start holds its turn, cleanup included; the starts waiting for theirs, in order.
    private var isStartRunning = false
    private var startsWaiting: [CheckedContinuation<Void, Never>] = []
    /// How many starts wait for their turn; a test waits for one to queue.
    var startsWaitingCount: Int { startsWaiting.count }
    /// How a start checks its node's host (`NodeAddress.check`); a test holds it to stop a start during the check.
    var checkNodeAddress: @Sendable (String) async -> NodeAddress.Check = { await NodeAddress.check($0) }

    public nonisolated init(
        settings: any TunnelSettingsProviding,
        configuration: DVPNCoreConfiguration
    ) {
        storage = settings
        self.configuration = configuration
    }
}

// MARK: - Status

public extension TunnelManager {
    internal var lastTunnel: TunnelContainer? {
        service?.tunnels.last
    }

    /// Synchronous snapshot; `false` until the service has been loaded. Prefer `isActive()`.
    internal var isTunnelActive: Bool {
        service?.tunnels.last?.status == .connected
    }

    func isActive() async -> Bool {
        (try? await loadService())?.tunnels.last?.status == .connected
    }

    /// The node the running tunnel connects to, as its provider recorded it, or nil while the tunnel is down or when
    /// the provider did not say: a proxy engine's addresses (a host name's, comma-separated), or the host as written
    /// (an address, or WireGuard's host name).
    nonisolated func connectedNode() -> String? {
        TunnelStateStore.server()
    }

    /// Waits until the connected tunnel can carry traffic (WireGuard: first handshake done;
    /// Xray: immediately). Returns `false` when not connected or after `timeout`.
    func waitUntilReady(timeout: Duration = .seconds(10)) async -> Bool {
        guard let tunnel = (try? await loadService())?.tunnels.last else { return false }
        return await tunnel.waitUntilReady(timeout: timeout)
    }

    /// Like `waitUntilReady(timeout:)`, counting only a WireGuard handshake made after `date`: after a network change,
    /// the tunnel carries traffic again once a handshake has gone through the new network. Proxy engines: at once.
    func waitUntilReady(since date: Date, timeout: Duration = .seconds(10)) async -> Bool {
        guard let tunnel = (try? await loadService())?.tunnels.last else { return false }
        return await tunnel.waitUntilReady(since: date, timeout: timeout)
    }

    /// When the running connection connected; nil while the tunnel is not connected. The extension's own start comes
    /// first (`TunnelStartDate`), as the system's date moves later by the time the device slept since the connect. An
    /// extension that gives none within `startDateTimeout` (one from an earlier version) leaves the system's date.
    func connectedDate() async -> Date? {
        guard let tunnel = (try? await loadService())?.tunnels.last, tunnel.status == .connected else { return nil }
        if let start = await tunnel.providerStartDate(timeout: Self.startDateTimeout) { return start }
        return tunnel.tunnelProvider.connectedDate
    }

    /// The device's own network (Wi-Fi, wired, cellular), read past the VPN: the current one, then each change.
    nonisolated func deviceNetwork() -> AsyncStream<DeviceNetwork> {
        DeviceNetwork.changes(of: DevicePath.monitored())
    }

    /// Loads the tunnel service ahead of the first `start`/`stop`.
    internal func prepare() async throws(TunnelsServiceError) {
        _ = try await loadService()
    }

    /// Status and error events of the managed tunnel. Starts with the latest known status.
    nonisolated func events() -> AsyncStream<TunnelEvent> {
        broadcaster.subscribe()
    }
}

// MARK: - Start / stop

public extension TunnelManager {
    /// Starts the tunnel engine that serves the credentials' node type. Returns once connected (and,
    /// for the WireGuard family, once the first handshake is seen).
    ///
    /// One start runs at a time: a start begins once the one before it has ended. Cancelling the calling task, or a
    /// `stop()` while the start runs or waits for its turn, ends it with `.cancelled`: what it began is stopped,
    /// on-demand is turned off, and no error is sent on `events()`.
    func start(from credentials: ConnectionCredentials) async throws(TunnelsServiceError) {
        try await inStartTurn { () async throws(TunnelsServiceError) in
            guard !isStartCancelled else { throw .cancelled }
            try checkAddress(of: credentials)
            try await checkResolvedAddress(of: credentials)
            guard !isStartCancelled else { throw .cancelled }
            logStart(of: credentials)
            switch credentials.nodeType.tunnelProtocolID {
            case .wireGuard:
                try await startWireguard(from: credentials)
            case .xray:
                try await startXray(from: credentials)
            case .hysteria:
                try await startHysteria(from: credentials)
            }
        }
    }

    /// Disables on-demand and stops the managed tunnel. Returns once it is disconnected. A start under way, or waiting
    /// for its turn, ends with `.cancelled`.
    func stop() async throws(TunnelsServiceError) {
        currentStart?.isStopped = true
        stopCount += 1
        let service = try await loadService()
        await service.startDeactivationOfActiveTunnel()
    }

    /// Applies Connect On Demand to the saved profile at once and leaves the tunnel as it is: nothing starts or stops.
    /// Off turns the system's on-demand off, so a tunnel that drops stays down; it always saves, as a refused save may
    /// have left the profile in memory unlike the system's. On turns it on only while the profile is enabled and the
    /// tunnel is up (connecting, connected or reconnecting), read afresh: on a tunnel that is down, or that a `stop()`
    /// under way has disabled, it would make the system start it, so the next start turns it on. Every start reads the
    /// setting from `TunnelSettingsProviding.isConnectOnDemandEnabled`: store it there first. Throws when the system
    /// refuses the save; with no profile yet there is nothing to change.
    ///
    /// It takes its turn as a start does, so it never saves the profile while a start or another change saves it: a
    /// change made during a start applies once the start has ended, to the tunnel the start left.
    func setConnectOnDemand(_ isEnabled: Bool) async throws(TunnelsServiceError) {
        try await inStartTurn { () async throws(TunnelsServiceError) in
            let service = try await loadService()
            guard let tunnel = service.tunnels.last else { return }
            let profile = tunnel.tunnelProvider
            if isEnabled {
                tunnel.refreshStatus()
                let isUp = [.connecting, .connected, .reasserting].contains(tunnel.status)
                guard !profile.isOnDemandEnabled, profile.isEnabled, isUp else { return }
            }
            logger.notice("Connect On Demand \(isEnabled ? "on" : "off", privacy: .public) for '\(tunnel.name, privacy: .public)'")
            try await service.save(tunnel, isEnabled: profile.isEnabled, isOnDemandEnabled: isEnabled)
        }
    }
}

// MARK: - WireGuard

extension TunnelManager {
    func startWireguard(from credentials: ConnectionCredentials) async throws(TunnelsServiceError) {
        let descriptor = try requiredDescriptor(for: .wireGuard)
        let service = try await loadService()

        if tunnelModel.peersModel.isEmpty { throw .emptyCredentials }

        guard let rawKey = credentials.privateKey, let privateKey = PrivateKey(base64Key: rawKey) else {
            throw .emptyCredentials
        }
        // AmneziaWG is WireGuard plus extra `[Interface]` parameters; both run in the WireGuard extension.
        let wg: WireGuardEndpoint
        let amneziaParameters: [String: String]
        switch credentials.endpoint {
        case let .wireGuard(endpoint):
            wg = endpoint
            amneziaParameters = [:]
        case let .amneziaWG(endpoint):
            wg = endpoint.wireGuard
            // A node sets the handshake's S, H and I values only; junk packets and timing are the client's.
            amneziaParameters = AmneziaWGJunkDefaults.filling(endpoint.parameters.filter {
                AmneziaWGEndpoint.nodeParameterKeys.contains($0.key.uppercased())
            })
        case .v2ray, .xrayNode, .hysteria:
            throw .emptyCredentials
        }

        tunnelModel.interfaceModel[.name] = descriptor.tunnelName
        Self.configureBackendNode(tunnelModel, privateKey: privateKey, endpoint: wg, dns: storage.selectedDNS.address)

        let tunnelConfiguration: TunnelConfiguration
        switch tunnelModel.save() {
        case let .failure(error):
            throw .addTunnelFailed(systemError: error)
        case let .success(configuration):
            do {
                tunnelConfiguration = try configuration.applyingAmneziaWG(amneziaParameters)
            } catch {
                logger.error("Invalid AmneziaWG parameters: \(error.logDescription, privacy: .public)")
                throw .addTunnelFailed(systemError: error)
            }
        }

        recordAddress(of: credentials)
        let tunnel: TunnelContainer
        if let existing = service.tunnels.last {
            try await service.modify(
                tunnel: existing,
                isOnDemandEnabled: storage.isConnectOnDemandEnabled,
                tunnelConfiguration: tunnelConfiguration
            )
            tunnel = existing
        } else {
            tunnel = try await service.add(
                tunnelConfiguration: tunnelConfiguration,
                isOnDemandEnabled: storage.isConnectOnDemandEnabled
            )
        }

        try await activate(tunnel, in: service)
    }
}

// MARK: - Backend WireGuard node

extension TunnelManager {
    /// Writes a backend WireGuard node into `model`. The model is seeded from the last stored
    /// configuration (possibly another node type), so every field the backend does not provide is cleared
    /// here: a leftover preshared key, for one, makes the server accept our handshake initiation but
    /// makes us reject its response ("Received invalid response message"), i.e. a tunnel that never handshakes.
    static func configureBackendNode(_ model: TunnelModel, privateKey: PrivateKey, endpoint wg: WireGuardEndpoint, dns: String) {
        model.interfaceModel[.privateKey] = privateKey.base64Key
        model.interfaceModel[.publicKey] = privateKey.publicKey.base64Key
        model.interfaceModel[.dns] = dns
        model.interfaceModel[.addresses] = "\(wg.clientAddress)/32"
        model.interfaceModel[.mtu] = ""
        // The system picks the local port: the node's port is where the node listens, not one for this device to bind.
        model.interfaceModel[.listenPort] = ""

        let port = String(wg.port)
        // An IPv6 address goes in brackets, as wg-quick writes it: without them the endpoint's parser, which also checks
        // the host's characters, takes the host up to its first colon.
        let host = IPv6Address(wg.host) == nil ? wg.host : "[\(wg.host)]"
        model.peersModel[0][.endpoint] = "\(host):\(port)"
        model.peersModel[0][.publicKey] = wg.peerPublicKey
        model.peersModel[0][.preSharedKey] = ""
        model.peersModel[0][.allowedIPs] = constants.allowedIPs
        model.peersModel[0][.persistentKeepAlive] = constants.persistentKeepAlive
    }
}

// MARK: - XRAY

extension TunnelManager {
    /// Both Xray node types end in the same typed model; each selection rule set is the node type's own.
    func startXray(from credentials: ConnectionCredentials) async throws(TunnelsServiceError) {
        guard let uid = credentials.uid else {
            throw .emptyCredentials
        }
        var model: XConfigurationModel
        switch credentials.endpoint {
        case let .v2ray(node):
            do {
                model = try V2RayNodeSelection.model(for: node, uuid: uid)
            } catch {
                logger.error("V2RAY node \(node.host, privacy: .public) offers no inbound this client can use: \(error.logDescription, privacy: .public)")
                throw .emptyCredentials
            }
        case let .xrayNode(node):
            do {
                model = try XrayNodeSelection.model(for: node, uuid: uid)
            } catch {
                logger.error("XRAY node \(node.host, privacy: .public) offers no inbound this client can use")
                throw .emptyCredentials
            }
        case .wireGuard, .amneziaWG, .hysteria:
            throw .emptyCredentials
        }
        model.obfuscation = selectedObfuscation
        let descriptor = try requiredDescriptor(for: .xray)
        recordAddress(of: credentials)
        try await startXray(source: .model(model), descriptor: descriptor)
    }

    /// The app's obfuscation setting, read at connect time so a toggle applies to the next connection.
    var selectedObfuscation: XObfuscation {
        storage.isObfuscationEnabled ? .tlsFragment(.init()) : .none
    }

    /// Stores the source in the App Group and activates the Xray tunnel.
    func startXray(source: XraySource, descriptor: TunnelProtocolDescriptor) async throws(TunnelsServiceError) {
        let service = try await loadService()
        TunnelConfigDirectories.storeDNS(storage.selectedDNS)
        do {
            try XraySourceStore.save(source)
        } catch {
            logger.error("Failed to store Xray configuration: \(error.logDescription, privacy: .public)")
            throw .addTunnelFailed(systemError: error)
        }
        let tunnel = try await service.startProxyTunnel(descriptor, isOnDemandEnabled: storage.isConnectOnDemandEnabled)
        try await activate(tunnel, in: service)
    }
}

// MARK: - Private

extension TunnelManager {
    /// The app-declared descriptor for `id`, or `.unsupportedProtocol` when this app does not ship it.
    func requiredDescriptor(for id: TunnelProtocolID) throws(TunnelsServiceError) -> TunnelProtocolDescriptor {
        guard let descriptor = configuration.descriptor(for: id) else {
            logger.error("Protocol \(id.rawValue, privacy: .public) is not declared by this app")
            throw .unsupportedProtocol
        }
        return descriptor
    }
}

extension TunnelManager {
    func loadService() async throws(TunnelsServiceError) -> TunnelsService {
        if let service { return service }

        let creation = serviceCreation ?? Task { try await TunnelsService.create() }
        serviceCreation = creation

        let created: TunnelsService
        do {
            created = try await creation.value
        } catch let error as TunnelsServiceError {
            serviceCreation = nil
            throw error
        } catch {
            serviceCreation = nil
            throw .loadTunnelsFailed(systemError: error)
        }

        if service == nil {
            attach(created)
        }
        return created
    }

    func attach(_ service: TunnelsService) {
        self.service = service
        service.refreshStatuses()
        // A config written by an older app version (pre-XraySource) cannot decode; drop it, the next connect rewrites it.
        XraySourceStore.removeIfUnreadable()

        if let tunnel = service.tunnels.last {
            tunnelModel = TunnelModel(tunnelConfiguration: tunnel.tunnelConfiguration)
        }
        prepareTunnelModel()

        eventForwarding = Task { [weak self] in
            for await event in service.events() {
                guard let self else { return }
                if case .error = event {
                    broadcaster.send(event, remember: false)
                } else {
                    broadcaster.send(event)
                }
            }
        }
        logger.info("Tunnel service created.")
    }

    func prepareTunnelModel() {
        if tunnelModel.peersModel.isEmpty {
            tunnelModel.appendEmptyPeer()
        }
        tunnelModel.peersModel[0][.allowedIPs] = constants.allowedIPs
        tunnelModel.peersModel[0][.persistentKeepAlive] = constants.persistentKeepAlive
    }

    /// How long a WireGuard-family tunnel may stay `.connected` without a handshake before the
    /// connection attempt is declared failed (the engine retries the handshake every 5 s).
    static let handshakeTimeout: Duration = .seconds(10)

    /// How long a failed start waits for its provider to acknowledge that the coming stop follows a failure
    /// (`TunnelContainer.announceFailedStop(timeout:)`); the stop goes ahead after it either way.
    static let failedStopNoticeTimeout: Duration = .seconds(2)

    /// How long `connectedDate()` waits for the extension's own start before it takes the system's date.
    static let startDateTimeout: Duration = .seconds(1)

    /// Turns on-demand off after a start that failed or timed out, so the system does not keep retrying the tunnel in
    /// the background while the app shows it down. A refused save is tried once more, then logged: the profile keeps
    /// on-demand on and the next connect saves it again.
    private func turnOnDemandOff(for tunnel: TunnelContainer, in service: TunnelsService) async {
        for attempt in 1 ... 2 {
            do {
                try await service.set(onDemandEnabled: false, for: tunnel)
                return
            } catch {
                logger.error("Turning on-demand off after a failed start failed (attempt \(attempt)): \(error.logDescription, privacy: .public)")
            }
        }
    }

    func activate(_ tunnel: TunnelContainer, in service: TunnelsService) async throws(TunnelsServiceError) {
        try await inStartTurn { () async throws(TunnelsServiceError) in
            try await activateInTurn(tunnel, in: service)
        }
    }

    private func activateInTurn(_ tunnel: TunnelContainer, in service: TunnelsService) async throws(TunnelsServiceError) {
        // The profile may be saved with on-demand on: a start cancelled by now must not leave the system starting it.
        guard !isStartCancelled else { return try await endCancelledStart(of: tunnel, in: service) }
        let isProxyEngine = tunnel.descriptor?.id == .xray || tunnel.descriptor?.id == .hysteria
        if isProxyEngine { ProxyStartErrorStore.clear() }
        do {
            try await service.startActivation(of: tunnel)
        } catch {
            if isStartCancelled { return try await endCancelledStart(of: tunnel, in: service) }
            var error = error
            // The extension cannot return its error text through NetworkExtension; it leaves it in the App Group.
            if isProxyEngine, let recorded = ProxyStartErrorStore.load() {
                error = .startingFailed(systemError: NSError.newError(recorded.message))
            }
            // A connect with Connect On Demand on saved the profile with on-demand on. A start that failed must not leave the
            // system retrying it in the background while the app shows "disconnected", and one that timed
            // out may still be connecting: stop both, as the handshake timeout below does.
            // A start that failed wrote its provider's log file, and its tunnel is down, so nothing is announced. One
            // that timed out is announced as a failure, so its stop writes the file; a provider still inside its start
            // may not answer in time, and that stop then writes nothing.
            await tunnel.announceFailedStop(timeout: Self.failedStopNoticeTimeout)
            await turnOnDemandOff(for: tunnel, in: service)
            await service.startDeactivation(of: tunnel)
            broadcaster.send(.error(error), remember: false)
            throw .activationFailed(error)
        }

        // `.connected` only means the provider started. A WireGuard/AmneziaWG tunnel with wrong keys or a
        // dead peer stays "connected" forever without carrying traffic, so require the first handshake
        // here and fail fast instead of leaving the app verifying a tunnel that will never work.
        // Only a *positively observed* absence counts: if the extension cannot report its runtime
        // configuration, the tunnel is left running rather than torn down on a blind diagnostic.
        guard !isStartCancelled else { return try await endCancelledStart(of: tunnel, in: service) }
        guard tunnel.descriptor?.readiness == .wireGuardHandshake else { return }
        let readiness = await tunnel.readiness(timeout: Self.handshakeTimeout)
        guard !isStartCancelled else { return try await endCancelledStart(of: tunnel, in: service) }
        switch readiness {
        case .completed:
            return
        case let .unavailable(reason):
            logger.warning("Cannot verify the handshake for '\(tunnel.name, privacy: .public)' (\(reason, privacy: .public)); keeping the tunnel")
            return
        case .timedOut:
            logger.error("No handshake within \(Self.handshakeTimeout, privacy: .public) for '\(tunnel.name, privacy: .public)'; stopping")
            // The provider sees this stop as `.userInitiated`, which writes no log file; the notice makes it write one.
            await tunnel.announceFailedStop(timeout: Self.failedStopNoticeTimeout)
            await turnOnDemandOff(for: tunnel, in: service)
            await service.startDeactivation(of: tunnel)
            let error = TunnelActivationError.handshakeTimedOut
            broadcaster.send(.error(error), remember: false)
            throw .activationFailed(error)
        }
    }
}

// MARK: - One start at a time

extension TunnelManager {
    /// A start that holds its turn; `stop()` marks it stopped, which ends it as a cancel.
    @MainActor
    final class StartTurn {
        var isStopped = false
    }

    /// The turn the current task's start holds, so a start already in its turn (`start(from:)` reaching `activate`) is
    /// not made to wait for itself.
    @TaskLocal static var heldTurn: StartTurn?

    /// Whether the start in this task was cancelled, by its task or by a `stop()`.
    var isStartCancelled: Bool {
        Task.isCancelled || Self.heldTurn?.isStopped == true
    }

    /// Runs `body` once the start before it has ended, cleanup included, so a stop that ends a cancelled start never
    /// reaches the next one's tunnel. A `stop()` that came while it waited marks its turn stopped.
    func inStartTurn(_ body: () async throws(TunnelsServiceError) -> Void) async throws(TunnelsServiceError) {
        if Self.heldTurn != nil { return try await body() }
        let stopsBefore = stopCount
        while isStartRunning {
            await withCheckedContinuation { startsWaiting.append($0) }
        }
        isStartRunning = true
        defer {
            isStartRunning = false
            if !startsWaiting.isEmpty { startsWaiting.removeFirst().resume() }
        }

        let turn = StartTurn()
        turn.isStopped = stopCount != stopsBefore
        currentStart = turn
        defer { if currentStart === turn { currentStart = nil } }
        do {
            try await Self.$heldTurn.withValue(turn) { try await body() }
        } catch let error as TunnelsServiceError {
            throw error
        } catch {
            throw .cancelled
        }
    }

    /// Ends a cancelled start: on-demand off and the tunnel stopped, in a task of its own so the cancel does not cut
    /// the stop short. Nothing is announced to the provider and no error is sent on `events()`: a cancel is not a failure.
    func endCancelledStart(of tunnel: TunnelContainer, in service: TunnelsService) async throws(TunnelsServiceError) {
        await Task { @MainActor in
            await self.turnOnDemandOff(for: tunnel, in: service)
            await service.startDeactivation(of: tunnel)
        }.value
        logger.notice("The start of '\(tunnel.name, privacy: .public)' was cancelled; the tunnel is stopped")
        throw .cancelled
    }
}

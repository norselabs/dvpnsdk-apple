//
//  TunnelManagerActivationTests.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNSDK
@testable import DVPNTunnel
import DVPNXRayCore
import Foundation
import NetworkExtension
import Testing
import WireGuardKitTypes

/// What `TunnelManager` does when a start fails: on-demand goes off and the attempt stops,
/// a proxy engine's recorded reason reaches the error, and a WireGuard tunnel without a first handshake
/// is stopped. A stop that follows a failure is announced to the provider first, so the provider writes its log
/// file (`ExtensionLogFile`); a stop the app asks for otherwise is not.
///
/// Every proxy start clears the shared `ProxyStartErrorStore`, and every start past its checks writes the shared
/// `NodeAddressStore` (App Group defaults), so the suite runs serially.
@MainActor
@Suite(.serialized, .sharesTunnelState)
struct TunnelManagerActivationTests {
    private let configuration = DVPNCoreConfiguration(
        appGroupID: "group.com.example.vpn.tests",
        protocols: [
            TunnelProtocolDescriptor(
                id: .wireGuard, providerBundleID: "com.example.vpn.wireguard-ne", tunnelName: "WireGuard", readiness: .wireGuardHandshake
            ),
            TunnelProtocolDescriptor(id: .xray, providerBundleID: "com.example.vpn.v2ray-ne", tunnelName: "Xray", readiness: .immediate),
        ]
    )

    init() {
        DVPNCore.bootstrap(configuration)
    }

    @Test
    func aFailedStartTurnsOnDemandOffAndStopsTheAttempt() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.isOnDemandEnabled = true
        profile.startOutcomes = [.fail]
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            if case .activationFailed = error as? TunnelsServiceError { return true }
            return false
        }
        #expect(!profile.isOnDemandEnabled)
        #expect(tunnel.status == .disconnected)
        #expect(!profile.messages.contains(ExtensionLogFile.failedStopNotice), "the tunnel is down")
    }

    /// A start still connecting when its time runs out is stopped as a failure, announced first.
    @Test
    func aStartThatTimesOutAnnouncesItsStop() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.startOutcomes = [.stayConnecting]
        var announcedBeforeTheStop = false
        profile.onStop = { [unowned profile] in
            announcedBeforeTheStop = profile.messages.contains(ExtensionLogFile.failedStopNotice)
        }
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            if case .activationFailed = error as? TunnelsServiceError { return true }
            return false
        }
        #expect(announcedBeforeTheStop)
        #expect(profile.stops == 1)
    }

    /// A save the system refuses after a failed start is tried once more, and the failure still reaches the caller.
    @Test
    func aRefusedOnDemandOffIsTriedOnceMore() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.isOnDemandEnabled = true
        profile.startOutcomes = [.fail]
        struct Refused: Error {}
        profile.onStart = { profile.saveError = Refused() }
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)
        let savesBefore = profile.saves

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            if case .activationFailed = error as? TunnelsServiceError { return true }
            return false
        }
        // Two attempts to turn on-demand off; this path saved nothing before the start.
        #expect(profile.saves == savesBefore + 2)
        #expect(tunnel.status == .disconnected)
    }

    @Test
    func aProxyEnginesRecordedReasonReachesTheError() async throws {
        defer { ProxyStartErrorStore.clear() }
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.startOutcomes = [.fail]
        profile.onStart = { ProxyStartErrorStore.record("no valid outbound found") }
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            (error as? TunnelsServiceError).map { "\($0)".contains("no valid outbound found") } == true
        }
    }

    /// A peer that never answers, and a runtime configuration that lists no peer, which never carries traffic either.
    @Test(arguments: ["public_key=abc\nlast_handshake_time_sec=0\nrx_bytes=0\n", "private_key=00\nlisten_port=0\n"])
    func aWireGuardTunnelWithoutAHandshakeIsStopped(runtimeConfiguration: String) async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        profile.isOnDemandEnabled = true
        profile.messageAnswer = Data(runtimeConfiguration.utf8)
        var announcedBeforeTheStop = false
        profile.onStop = { [unowned profile] in
            announcedBeforeTheStop = profile.messages.contains(ExtensionLogFile.failedStopNotice)
        }
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            if case .activationFailed(.handshakeTimedOut) = error as? TunnelsServiceError { return true }
            return false
        }
        #expect(!profile.isOnDemandEnabled)
        #expect(profile.stops == 1)
        #expect(tunnel.status == .disconnected)
        #expect(announcedBeforeTheStop, "the provider takes the stop for the user's unless told")
    }

    /// A provider that never answers the announcement does not hold the stop up: the stop goes ahead after
    /// `TunnelManager.failedStopNoticeTimeout`.
    @Test(.timeLimit(.minutes(1)))
    func aProviderThatNeverAnswersIsStoppedAnyway() async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        profile.messageAnswer = Data("public_key=abc\nlast_handshake_time_sec=0\nrx_bytes=0\n".utf8)
        profile.unansweredMessages = [ExtensionLogFile.failedStopNotice]
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        await #expect {
            try await manager.activate(tunnel, in: service)
        } throws: { error in
            if case .activationFailed(.handshakeTimedOut) = error as? TunnelsServiceError { return true }
            return false
        }
        #expect(profile.messages.contains(ExtensionLogFile.failedStopNotice))
        #expect(profile.stops == 1)
        #expect(tunnel.status == .disconnected)
    }

    @Test
    func aWireGuardTunnelWithAHandshakeStaysUp() async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        profile.messageAnswer = Data("public_key=abc\nlast_handshake_time_sec=1790000000\n".utf8)
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        try await manager.activate(tunnel, in: service)

        #expect(tunnel.status == .connected)
        #expect(profile.stops == 0)
    }

    /// A stop the app asks for when nothing failed is not announced: the provider writes no log file, which an
    /// ordinary disconnect would wait for.
    @Test
    func aPlannedStopAnnouncesNothing() async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        profile.messageAnswer = Data("public_key=abc\nlast_handshake_time_sec=1790000000\n".utf8)
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)
        try await manager.activate(tunnel, in: service)

        try await manager.stop()

        #expect(profile.stops == 1)
        #expect(!profile.messages.contains(ExtensionLogFile.failedStopNotice))
    }

    /// Credentials without a WireGuard key fail before any profile is touched, for AmneziaWG as for WireGuard.
    @Test(arguments: [NodeType.wireguard, .amneziawg])
    func aStartWithoutAKeyFails(nodeType: NodeType) async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        let (manager, _) = makeManager([profile])
        let node = WireGuardEndpoint(
            host: "203.0.113.10", port: 51820, clientAddress: "10.10.0.2", peerPublicKey: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
        )
        let endpoint: ConnectionEndpoint = nodeType == .wireguard
            ? .wireGuard(node)
            : .amneziaWG(AmneziaWGEndpoint(wireGuard: node, parameters: [:]))

        await #expect(throws: TunnelsServiceError.emptyCredentials) {
            try await manager.start(from: ConnectionCredentials(nodeType: nodeType, endpoint: endpoint))
        }
        #expect(profile.saves == 0)
        #expect(profile.starts == 0)
    }

    /// A start stores its node's address for the extension's start line once it is past its checks, and one without an
    /// address forgets the previous; a start that fails before then leaves the address of the configuration a restart
    /// runs.
    @Test
    func aStartStoresItsNodesAddress() async throws {
        struct Refused: Error {}
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
            // A start past its checks then fails at the save.
            profile.saveError = Refused()
            let (manager, _) = makeManager([profile])
            let endpoint = ConnectionEndpoint.wireGuard(WireGuardEndpoint(
                host: "203.0.113.10", port: 51820, clientAddress: "10.10.0.2", peerPublicKey: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
            ))
            let server = Server(
                id: "srv-1", countryID: "DE", cityID: "c-1", name: "Berlin 1", isAvailable: true, serverProtocol: "WIREGUARD",
                address: "sentnode1qx7example"
            )
            let key = "WAmgVYXkbT2bCtdcDwolI88/iqlDu4tf4B9Bl6qaJ0U="
            NodeAddressStore.record("sentnode1qx7previous")
            defer { NodeAddressStore.record(nil) }

            // Without a key, the start fails at its checks.
            await #expect(throws: TunnelsServiceError.emptyCredentials) {
                try await manager.start(from: ConnectionCredentials(nodeType: .wireguard, endpoint: endpoint, server: server))
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7previous")

            await #expect(throws: TunnelsServiceError.self) {
                try await manager.start(from: ConnectionCredentials(nodeType: .wireguard, endpoint: endpoint, privateKey: key, server: server))
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7example")

            await #expect(throws: TunnelsServiceError.self) {
                try await manager.start(from: ConnectionCredentials(nodeType: .wireguard, endpoint: endpoint, privateKey: key))
            }
            #expect(NodeAddressStore.load() == nil)
        }
    }

    /// The proxy starts store it at the same point: a V2Ray start without a UUID, and a Hysteria start in an app that
    /// declares no Hysteria extension, fail at their checks and leave it; a V2Ray start past them replaces it.
    @Test
    func aProxyStartStoresItsNodesAddressOncePastItsChecks() async throws {
        struct Refused: Error {}
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            // A start past its checks then fails at the save.
            profile.saveError = Refused()
            let (manager, _) = makeManager([profile])
            let node = ConnectionEndpoint.v2ray(V2RayNodeEndpoint(
                host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
            ))
            let server = Server(
                id: "srv-2", countryID: "DE", cityID: "c-1", name: "Berlin 2", isAvailable: true, serverProtocol: "V2RAY",
                address: "sentnode1qx7example"
            )
            let uid = "11111111-2222-3333-4444-555555555555"
            NodeAddressStore.record("sentnode1qx7previous")
            defer { NodeAddressStore.record(nil) }

            await #expect(throws: TunnelsServiceError.emptyCredentials) {
                try await manager.start(from: ConnectionCredentials(nodeType: .v2ray, endpoint: node, server: server))
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7previous")

            await #expect(throws: TunnelsServiceError.unsupportedProtocol) {
                try await manager.start(from: ConnectionCredentials(
                    nodeType: .hysteria, endpoint: .hysteria(HysteriaEndpoint(host: "203.0.113.30", port: 443)), uid: uid,
                    server: server
                ))
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7previous")

            await #expect(throws: TunnelsServiceError.self) {
                try await manager.start(from: ConnectionCredentials(nodeType: .v2ray, endpoint: node, uid: uid, server: server))
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7example")
            #expect(profile.saves == 1, "past its checks, it reached the profile's save")
        }
    }

    /// Credentials built by hand get the decoder's address checks too, before anything is logged, stored or saved: a
    /// LAN address, a numeric form the resolver reads as loopback, and a host with a line break, for every node type.
    @Test(arguments: ["192.168.1.1", "fe80::1", "127.1", "node.example.com\nStarting the tunnel to the WIREGUARD node"])
    func aHandBuiltNodeAddressIsCheckedAtTheStart(host: String) async throws {
        try await withConfigurationFilesOfItsOwn {
            let wireGuard = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
            let xray = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            let (manager, _) = makeManager([wireGuard, xray])
            let uid = "11111111-2222-3333-4444-555555555555"
            let key = "WAmgVYXkbT2bCtdcDwolI88/iqlDu4tf4B9Bl6qaJ0U="
            let node = WireGuardEndpoint(
                host: host, port: 51820, clientAddress: "10.10.0.2", peerPublicKey: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
            )
            let inbound = V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)
            let credentials: [ConnectionCredentials] = [
                ConnectionCredentials(nodeType: .wireguard, endpoint: .wireGuard(node), privateKey: key),
                ConnectionCredentials(
                    nodeType: .amneziawg, endpoint: .amneziaWG(AmneziaWGEndpoint(wireGuard: node, parameters: [:])), privateKey: key
                ),
                ConnectionCredentials(nodeType: .v2ray, endpoint: .v2ray(V2RayNodeEndpoint(host: host, inbounds: [inbound])), uid: uid),
                ConnectionCredentials(nodeType: .xray, endpoint: .xrayNode(XrayNodeEndpoint(host: host, inbounds: [])), uid: uid),
                ConnectionCredentials(nodeType: .hysteria, endpoint: .hysteria(HysteriaEndpoint(host: host, port: 443)), uid: uid),
            ]
            NodeAddressStore.record("sentnode1qx7previous")
            defer { NodeAddressStore.record(nil) }

            for credentials in credentials {
                await #expect(throws: TunnelsServiceError.refusedNodeAddress) { try await manager.start(from: credentials) }
            }
            #expect(NodeAddressStore.load() == "sentnode1qx7previous")
            #expect(wireGuard.saves + xray.saves == 0)
        }
    }

    /// An AmneziaWG start takes the S, H and I values from the node, also from credentials built by hand, and the junk
    /// packets and timing from the client: a node's Jmin above our Jmax, or its timing keys, never reach the engine.
    @Test
    func anAmneziaWGStartTakesTheNodesKeysOnly() async throws {
        struct Refused: Error {}
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
            // A start past its checks then fails at the save, after writing the configuration.
            profile.saveError = Refused()
            let (manager, _) = makeManager([profile])
            let node = WireGuardEndpoint(
                host: "203.0.113.10", port: 51820, clientAddress: "10.10.0.2", peerPublicKey: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
            )
            let parameters = ["S1": "15", "H1": "1234567891", "Jc": "65535", "Jmin": "65535", "RekeyTimeout": "0-1"]
            defer { NodeAddressStore.record(nil) }

            await #expect(throws: TunnelsServiceError.self) {
                try await manager.start(from: ConnectionCredentials(
                    nodeType: .amneziawg, endpoint: .amneziaWG(AmneziaWGEndpoint(wireGuard: node, parameters: parameters)),
                    privateKey: "WAmgVYXkbT2bCtdcDwolI88/iqlDu4tf4B9Bl6qaJ0U="
                ))
            }
            let interface = try #require(profile.tunnelConfiguration).interface
            #expect(interface.initPacketJunkSize == 15)
            #expect(interface.initPacketMagicHeader == "1234567891")
            #expect(interface.junkPacketCount == 4)
            #expect(interface.junkPacketMinSize == 64)
            #expect(interface.junkPacketMaxSize == 256)
            #expect(interface.rekeyTimeout == nil)
        }
    }

    /// Runs `body` with the configuration files in a directory of their own, removed afterwards: a test process cannot
    /// write the App Group container.
    private func withConfigurationFilesOfItsOwn(_ body: () async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await TunnelConfigDirectories.$homeDirectoryOverride.withValue(directory) {
            try await body()
        }
    }

    /// A manager over a service of fake profiles that report their status changes to it. Every wait runs on `clock`:
    /// at once by default, never by itself on a `ParkedClock`.
    private func makeManager(
        _ profiles: [FakeTunnelProfile],
        clock: any Clock<Duration> = StepClock()
    ) -> (TunnelManager, TunnelsService) {
        let store = FakeTunnelProfileStore()
        store.profiles = profiles
        let service = TunnelsService(tunnelProviders: profiles, store: store, clock: clock)
        profiles.forEach { $0.onStatusChange = { [weak service] in service?.profileStatusDidChange($0) } }
        let manager = TunnelManager(settings: FakeTunnelSettings(), configuration: configuration)
        manager.attach(service)
        return (manager, service)
    }
}

// MARK: - Cancel

/// Cancel reaches a start at every step: the start stops what it began, turns on-demand off, sends no error on the
/// event stream and throws `.cancelled`, so a caller that cancelled never hears of a failure afterwards. A cancel is
/// not a failure, so the provider is not asked to write its log file. On the parked clock no wait ends by itself.
extension TunnelManagerActivationTests {
    @Test(.timeLimit(.minutes(1)))
    func cancellingAStartThatIsStillConnectingStopsItQuietly() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        // The system reports a stop's end after the stop call returns, as NetworkExtension does.
        profile.reportsStopLater = true
        profile.isOnDemandEnabled = true
        profile.startOutcomes = [.stayConnecting]
        let (manager, service) = makeManager([profile], clock: ParkedClock())
        let tunnel = try #require(service.tunnels.first)
        let log = TunnelEventLog(manager)
        let (attempts, attempted) = AsyncStream<Void>.makeStream()
        profile.onStart = { attempted.yield() }

        let start = Task { try await manager.activate(tunnel, in: service) }
        var attemptsSeen = attempts.makeAsyncIterator()
        _ = await attemptsSeen.next()
        start.cancel()

        await #expect(throws: TunnelsServiceError.cancelled) { try await start.value }
        #expect(profile.stops == 1)
        #expect(!profile.isOnDemandEnabled)
        #expect(tunnel.status == .disconnected)
        #expect(!profile.messages.contains(ExtensionLogFile.failedStopNotice))
        #expect(await log.errors().isEmpty)
    }

    /// The handshake wait ends on a cancel too: its poll sleeps on the clock and would otherwise go round until its
    /// deadline, then report `handshakeTimedOut` after the caller cancelled.
    @Test(.timeLimit(.minutes(1)))
    func cancellingAStartThatWaitsForTheHandshakeStopsItQuietly() async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        // The system reports a stop's end after the stop call returns, as NetworkExtension does.
        profile.reportsStopLater = true
        profile.isOnDemandEnabled = true
        profile.messageAnswer = Data("public_key=abc\nlast_handshake_time_sec=0\nrx_bytes=0\n".utf8)
        let (manager, service) = makeManager([profile], clock: ParkedClock())
        let tunnel = try #require(service.tunnels.first)
        let log = TunnelEventLog(manager)
        let (probes, probed) = AsyncStream<Void>.makeStream()
        profile.onMessage = { probed.yield() }

        let start = Task { try await manager.activate(tunnel, in: service) }
        var probesSeen = probes.makeAsyncIterator()
        _ = await probesSeen.next()
        start.cancel()

        await #expect(throws: TunnelsServiceError.cancelled) { try await start.value }
        #expect(profile.stops == 1)
        #expect(!profile.isOnDemandEnabled)
        #expect(tunnel.status == .disconnected)
        #expect(profile.messages.count == 1, "the poll stops at the cancel instead of probing on")
        #expect(await log.errors().isEmpty)
    }

    /// A stop while a start is under way ends that start the same way, for a caller that stops rather than cancels.
    @Test(.timeLimit(.minutes(1)))
    func aStopDuringAStartEndsTheStartQuietly() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.isOnDemandEnabled = true
        profile.startOutcomes = [.stayConnecting]
        let (manager, service) = makeManager([profile], clock: ParkedClock())
        let tunnel = try #require(service.tunnels.first)
        let log = TunnelEventLog(manager)
        let (attempts, attempted) = AsyncStream<Void>.makeStream()
        profile.onStart = { attempted.yield() }

        let start = Task { try await manager.activate(tunnel, in: service) }
        var attemptsSeen = attempts.makeAsyncIterator()
        _ = await attemptsSeen.next()
        try await manager.stop()

        await #expect(throws: TunnelsServiceError.cancelled) { try await start.value }
        #expect(profile.stops == 1)
        #expect(!profile.isOnDemandEnabled)
        #expect(tunnel.status == .disconnected)
        #expect(await log.errors().isEmpty)
    }

    /// A stop and a forget that land while a start checks its node's address, one right after the other, end the start
    /// there: it stores no configuration, no node address and no profile after them.
    @Test(.timeLimit(.minutes(1)))
    func aStopDuringTheAddressCheckWritesNothing() async throws {
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            let (manager, _) = makeManager([profile])
            let log = TunnelEventLog(manager)
            let (checks, checking) = AsyncStream<Void>.makeStream()
            let (releases, release) = AsyncStream<Void>.makeStream()
            manager.checkNodeAddress = { host in
                checking.yield()
                var gate = releases.makeAsyncIterator()
                _ = await gate.next()
                return .addresses([host])
            }
            let node = ConnectionEndpoint.v2ray(V2RayNodeEndpoint(
                host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
            ))
            let credentials = ConnectionCredentials(nodeType: .v2ray, endpoint: node, uid: "11111111-2222-3333-4444-555555555555")
            NodeAddressStore.record("sentnode1qx7previous")
            defer { NodeAddressStore.record(nil) }

            let start = Task { try await manager.start(from: credentials) }
            var checksSeen = checks.makeAsyncIterator()
            _ = await checksSeen.next()
            try await manager.stop()
            manager.forgetStoredConfiguration()
            release.yield()

            await #expect(throws: TunnelsServiceError.cancelled) { try await start.value }
            #expect(profile.saves == 0)
            #expect(profile.starts == 0)
            #expect((try? XraySourceStore.loadCurrent()) == nil)
            #expect(NodeAddressStore.load() == "sentnode1qx7previous")
            #expect(await log.errors().isEmpty)
        }
    }

    /// A cancel that comes while the profile is being saved starts nothing, and turns off the on-demand the save turned
    /// on, so the system does not start the tunnel by itself.
    @Test(.timeLimit(.minutes(1)))
    func aStartCancelledWhileItSavesTheProfileStartsNothing() async throws {
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            let (manager, _) = makeManager([profile], clock: ParkedClock())
            let log = TunnelEventLog(manager)
            let node = ConnectionEndpoint.v2ray(V2RayNodeEndpoint(
                host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
            ))
            let credentials = ConnectionCredentials(nodeType: .v2ray, endpoint: node, uid: "11111111-2222-3333-4444-555555555555")
            defer { NodeAddressStore.record(nil) }
            var start: Task<Void, any Error>?
            profile.onSave = { start?.cancel() }

            start = Task { try await manager.start(from: credentials) }

            await #expect(throws: TunnelsServiceError.cancelled) { try await start?.value }
            #expect(profile.starts == 0)
            #expect(!profile.isOnDemandEnabled)
            #expect(await log.errors().isEmpty)
        }
    }

    /// A start that follows a cancelled one (another node asked for while the tunnel was starting) begins once the
    /// cancelled start has stopped what it began, so that stop never ends the new tunnel.
    @Test(.timeLimit(.minutes(1)))
    func aStartAfterACancelledStartWaitsForItsStop() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.startOutcomes = [.stayConnecting, .connect]
        profile.reportsStopLater = true
        let (manager, service) = makeManager([profile], clock: ParkedClock())
        let tunnel = try #require(service.tunnels.first)
        let (attempts, attempted) = AsyncStream<Void>.makeStream()
        profile.onStart = { attempted.yield() }

        let first = Task { try await manager.activate(tunnel, in: service) }
        var attemptsSeen = attempts.makeAsyncIterator()
        _ = await attemptsSeen.next()
        first.cancel()
        let second = Task { try await manager.activate(tunnel, in: service) }

        await #expect(throws: TunnelsServiceError.cancelled) { try await first.value }
        try await second.value
        #expect(tunnel.status == .connected)
        #expect(profile.starts == 2)
        #expect(profile.stops == 1)
    }

    /// A start right after a `stop()` that ended the start before it waits for that start's cleanup, so the cleanup
    /// neither stops the new tunnel nor turns its on-demand off, and no error is sent.
    @Test(.timeLimit(.minutes(1)))
    func aStartRightAfterAStopThatEndedAStartKeepsItsTunnel() async throws {
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            profile.reportsStopLater = true
            profile.startOutcomes = [.stayConnecting, .connect]
            let (manager, _) = makeManager([profile], clock: ParkedClock())
            let log = TunnelEventLog(manager)
            let node = ConnectionEndpoint.v2ray(V2RayNodeEndpoint(
                host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
            ))
            let credentials = ConnectionCredentials(nodeType: .v2ray, endpoint: node, uid: "11111111-2222-3333-4444-555555555555")
            defer { NodeAddressStore.record(nil) }
            let (attempts, attempted) = AsyncStream<Void>.makeStream()
            profile.onStart = { attempted.yield() }

            let first = Task { try await manager.start(from: credentials) }
            var attemptsSeen = attempts.makeAsyncIterator()
            _ = await attemptsSeen.next()
            try await manager.stop()
            try await manager.start(from: credentials)

            await #expect(throws: TunnelsServiceError.cancelled) { try await first.value }
            #expect(profile.starts == 2)
            #expect(profile.connectionStatus == .connected)
            #expect(profile.isOnDemandEnabled)
            #expect(await log.errors().isEmpty)
        }
    }

    /// On-demand follows the tunnel through a cancel: off once a cancelled start has stopped, on again with the next
    /// start that connects, as with every start.
    @Test(.timeLimit(.minutes(1)))
    func onDemandIsOnAgainWithTheStartAfterACancel() async throws {
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            // The system reports a stop's end after the stop call returns, as NetworkExtension does.
            profile.reportsStopLater = true
            profile.startOutcomes = [.stayConnecting, .connect]
            let (manager, _) = makeManager([profile], clock: ParkedClock())
            let node = ConnectionEndpoint.v2ray(V2RayNodeEndpoint(
                host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
            ))
            let credentials = ConnectionCredentials(nodeType: .v2ray, endpoint: node, uid: "11111111-2222-3333-4444-555555555555")
            defer { NodeAddressStore.record(nil) }
            let (attempts, attempted) = AsyncStream<Void>.makeStream()
            profile.onStart = { attempted.yield() }

            let first = Task { try await manager.start(from: credentials) }
            var attemptsSeen = attempts.makeAsyncIterator()
            _ = await attemptsSeen.next()
            first.cancel()
            await #expect(throws: TunnelsServiceError.cancelled) { try await first.value }
            #expect(!profile.isOnDemandEnabled)

            try await manager.start(from: credentials)
            #expect(profile.isOnDemandEnabled)
            #expect(profile.connectionStatus == .connected)
        }
    }
}

// MARK: - Connected date and readiness

extension TunnelManagerActivationTests {
    /// The extension's own start, so a reader that starts later, after a sleep too, times the connection from its
    /// start: the system's date, which a sleep moves later, is not used then.
    @Test
    func theConnectedDateIsTheExtensionsStart() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        let start = Date(timeIntervalSince1970: 1_790_000_000.25)
        profile.connectedDate = start.addingTimeInterval(41)   // the system's, moved by a sleep
        profile.answers[TunnelStartDate.request] = TunnelStartDate.answer(start)
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        try await manager.activate(tunnel, in: service)
        #expect(await manager.connectedDate() == start)
        #expect(profile.messages.contains(TunnelStartDate.request))
    }

    /// An extension from an earlier version gives no start: the system's date, while the tunnel is up; none while it is
    /// down, whatever the profile still holds.
    @Test
    func anExtensionWithNoStartLeavesTheSystemsDate() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        let connected = Date(timeIntervalSince1970: 1_790_000_000)
        profile.connectedDate = connected
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        #expect(await manager.connectedDate() == nil)
        try await manager.activate(tunnel, in: service)
        #expect(await manager.connectedDate() == connected)
        try await manager.stop()
        #expect(await manager.connectedDate() == nil)
    }

    /// An extension that never answers does not hold the date up: the system's, after `startDateTimeout`.
    @Test(.timeLimit(.minutes(1)))
    func anExtensionThatNeverAnswersLeavesTheSystemsDate() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        let connected = Date(timeIntervalSince1970: 1_790_000_000)
        profile.connectedDate = connected
        profile.unansweredMessages = [TunnelStartDate.request]
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)

        try await manager.activate(tunnel, in: service)
        #expect(await manager.connectedDate() == connected)
    }

    /// After a network change a WireGuard tunnel is ready again only with a handshake made since the change.
    @Test(arguments: [("1790000050", "700000000", true), ("1790000050", "100000000", false), ("1790000000", "0", false)])
    func aWireGuardTunnelIsReadyAgainOnlyWithAHandshakeSinceTheChange(seconds: String, nanoseconds: String, isReady: Bool) async throws {
        let profile = FakeTunnelProfile(name: "WireGuard", providerBundleID: "com.example.vpn.wireguard-ne")
        profile.messageAnswer = Data(
            "public_key=abc\nlast_handshake_time_sec=\(seconds)\nlast_handshake_time_nsec=\(nanoseconds)\nrx_bytes=4096\n".utf8
        )
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)
        try await manager.activate(tunnel, in: service)
        let change = Date(timeIntervalSince1970: 1_790_000_050.5)

        #expect(await manager.waitUntilReady(since: change, timeout: .seconds(10)) == isReady)
    }

    /// A proxy engine has no handshake to wait for: it is ready again at once, and nothing is asked of its provider.
    @Test
    func aProxyTunnelIsReadyAgainAtOnce() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        let (manager, service) = makeManager([profile])
        let tunnel = try #require(service.tunnels.first)
        try await manager.activate(tunnel, in: service)

        #expect(await manager.waitUntilReady(since: .now, timeout: .seconds(10)))
        #expect(profile.messages.isEmpty)
    }

    /// A tunnel that is down is never ready.
    @Test
    func aTunnelThatIsDownIsNotReady() async {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        let (manager, _) = makeManager([profile])

        #expect(await !manager.waitUntilReady(since: .now, timeout: .seconds(10)))
    }
}

//
//  TunnelManagerStartTurnTests.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNSDK
@testable import DVPNTunnel
import DVPNXRayCore
import Foundation
import NetworkExtension
import Testing

/// What a start waiting for its turn does when it is stopped or cancelled before the start ahead of it ends: it starts
/// nothing and stops nothing. Every start past its checks writes the shared `NodeAddressStore` (App Group defaults),
/// so the suite runs serially.
@MainActor
@Suite(.serialized, .sharesTunnelState)
struct TunnelManagerStartTurnTests {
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

    /// A stop ends a start still waiting for its turn as well: once the start before it has ended, it starts nothing,
    /// and the tunnel stays down.
    @Test(.timeLimit(.minutes(1)))
    func aStopEndsAStartThatWaitsForItsTurn() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.startOutcomes = [.stayConnecting, .connect]
        let (manager, service) = makeManager([profile], clock: ParkedClock())
        let tunnel = try #require(service.tunnels.first)
        let log = TunnelEventLog(manager)
        let (attempts, attempted) = AsyncStream<Void>.makeStream()
        profile.onStart = { attempted.yield() }

        let first = Task { try await manager.activate(tunnel, in: service) }
        var attemptsSeen = attempts.makeAsyncIterator()
        _ = await attemptsSeen.next()
        let second = Task { try await manager.activate(tunnel, in: service) }
        while manager.startsWaitingCount == 0 {
            await Task.yield()
        }
        try await manager.stop()

        await #expect(throws: TunnelsServiceError.cancelled) { try await first.value }
        await #expect(throws: TunnelsServiceError.cancelled) { try await second.value }
        #expect(profile.starts == 1)
        #expect(tunnel.status == .disconnected)
        #expect(await log.errors().isEmpty)
    }

    /// A restart cancelled while it waits for its turn leaves the tunnel that the start before it connected: it stops
    /// nothing and starts nothing.
    @Test(.timeLimit(.minutes(1)))
    func aRestartCancelledWhileItWaitsLeavesTheTunnelUp() async throws {
        try await withConfigurationFilesOfItsOwn {
            let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
            profile.startOutcomes = [.connect, .connect]
            let (manager, _) = makeManager([profile])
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
            defer { NodeAddressStore.record(nil) }

            let start = Task { try await manager.start(from: credentials) }
            var checksSeen = checks.makeAsyncIterator()
            _ = await checksSeen.next()
            let restart = Task { try await manager.restart() }
            while manager.startsWaitingCount == 0 {
                await Task.yield()
            }
            restart.cancel()
            release.yield()

            try await start.value
            await #expect(throws: TunnelsServiceError.cancelled) { try await restart.value }
            #expect(profile.starts == 1)
            #expect(profile.stops == 0)
            #expect(profile.connectionStatus == .connected)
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

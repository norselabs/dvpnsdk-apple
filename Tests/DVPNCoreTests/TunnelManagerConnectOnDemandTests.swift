//
//  TunnelManagerConnectOnDemandTests.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNSDK
@testable import DVPNTunnel
import Foundation
import NetworkExtension
import Testing

/// Connect On Demand (`TunnelSettingsProviding.isConnectOnDemandEnabled`): with it off, every start enables the profile
/// and leaves the system's on-demand off, a restart too; `setConnectOnDemand(_:)` changes on-demand on the saved profile
/// and never starts or stops the tunnel.
///
/// Every start past its checks writes the shared `NodeAddressStore` and the proxy engines' files, so the suite runs
/// serially, each test in a configuration folder of its own.
@MainActor
@Suite(.serialized, .sharesTunnelState)
struct TunnelManagerConnectOnDemandTests {
    /// The descriptors match the other suites': `DVPNCore.bootstrap` writes a process-global one.
    private let configuration = DVPNCoreConfiguration(
        appGroupID: "group.com.example.vpn.tests",
        protocols: [
            TunnelProtocolDescriptor(
                id: .wireGuard, providerBundleID: "com.example.vpn.wireguard-ne", tunnelName: "WireGuard",
                readiness: .wireGuardHandshake
            ),
            TunnelProtocolDescriptor(id: .xray, providerBundleID: "com.example.vpn.v2ray-ne", tunnelName: "Xray", readiness: .immediate),
            TunnelProtocolDescriptor(
                id: .hysteria, providerBundleID: "com.example.vpn.hysteria-ne", tunnelName: "Hysteria", readiness: .immediate
            ),
        ]
    )

    init() {
        DVPNCore.bootstrap(configuration)
    }

    // MARK: Starts

    /// Each engine's first start (a new profile) and a later one (the saved profile rewritten): the profile is enabled,
    /// with on-demand as Connect On Demand says.
    @Test(arguments: TunnelProtocolID.allCases, [false, true])
    func aStartFollowsConnectOnDemand(engine: TunnelProtocolID, isConnectOnDemandEnabled: Bool) async throws {
        try await withConfigurationFilesOfItsOwn {
            defer { NodeAddressStore.record(nil) }
            let (manager, store) = makeManager([], isConnectOnDemandEnabled: isConnectOnDemandEnabled)

            try await manager.start(from: Self.credentials(for: engine))
            let profile = try #require(store.made.first)
            #expect(profile.connectionStatus == .connected)
            #expect(profile.isEnabled)
            #expect(profile.isOnDemandEnabled == isConnectOnDemandEnabled)

            profile.isEnabled = false
            profile.isOnDemandEnabled = !isConnectOnDemandEnabled
            try await manager.start(from: Self.credentials(for: engine))
            #expect(store.made.count == 1)
            #expect(profile.isEnabled)
            #expect(profile.isOnDemandEnabled == isConnectOnDemandEnabled)
        }
    }

    /// A restart starts each engine again from what is stored, with the settings as they are now: with Connect On Demand
    /// off, on-demand stays off.
    @Test(arguments: TunnelProtocolID.allCases)
    func aRestartWithConnectOnDemandOffLeavesOnDemandOff(engine: TunnelProtocolID) async throws {
        try await withConfigurationFilesOfItsOwn {
            defer { NodeAddressStore.record(nil) }
            let (manager, store) = makeManager([], isConnectOnDemandEnabled: false)
            try await manager.start(from: Self.credentials(for: engine))
            let profile = try #require(store.made.first)

            try await manager.restart()

            #expect(profile.starts == 2)
            #expect(profile.connectionStatus == .connected)
            #expect(profile.isEnabled)
            #expect(!profile.isOnDemandEnabled)
        }
    }

    // MARK: setConnectOnDemand

    @Test
    func turningItOffWhileConnectedTurnsOnDemandOffAndKeepsTheTunnel() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne", status: .connected)
        profile.isOnDemandEnabled = true
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(false)

        #expect(!profile.isOnDemandEnabled)
        #expect(profile.isEnabled)
        #expect(profile.saves == 1)
        #expect(profile.stops == 0)
        #expect(profile.connectionStatus == .connected)
    }

    @Test
    func turningItOnWhileConnectedTurnsOnDemandOnWithoutAStart() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne", status: .connected)
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(true)

        #expect(profile.isOnDemandEnabled)
        #expect(profile.isEnabled)
        #expect(profile.starts == 0)
        #expect(profile.stops == 0)
    }

    /// A tunnel that is down stays down: on-demand on would make the system start it. The next start turns it on.
    @Test(arguments: [true, false])
    func turningItOnWhileDownLeavesTheProfileAsItIs(isEnabled: Bool) async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.isEnabled = isEnabled
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(true)

        #expect(!profile.isOnDemandEnabled)
        #expect(profile.isEnabled == isEnabled)
        #expect(profile.saves == 0)
        #expect(profile.starts == 0)
    }

    /// A profile that a stop under way has already disabled, while its tunnel still reads as connected, keeps on-demand
    /// off: the stop ends with the tunnel down.
    @Test
    func turningItOnDuringAStopLeavesOnDemandOff() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne", status: .connected)
        profile.isEnabled = false
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(true)

        #expect(!profile.isOnDemandEnabled)
        #expect(profile.saves == 0)
    }

    /// Off saves even when the profile in memory already reads off: a refused save may have left it unlike the system's.
    @Test
    func turningItOffSavesAlsoWhenMemoryReadsOff() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne", status: .connected)
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(false)

        #expect(!profile.isOnDemandEnabled)
        #expect(profile.saves == 1)
    }

    /// A tunnel the system keeps bringing back while it is down (the network went, the VPN was turned off in the
    /// system's settings) stops being brought back.
    @Test
    func turningItOffWhileDownTurnsOnDemandOff() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne")
        profile.isOnDemandEnabled = true
        let manager = makeManager([profile]).manager

        try await manager.setConnectOnDemand(false)

        #expect(!profile.isOnDemandEnabled)
        #expect(profile.isEnabled)
        #expect(profile.starts == 0)
    }

    @Test
    func withNoProfileThereIsNothingToChange() async throws {
        let manager = makeManager([]).manager

        try await manager.setConnectOnDemand(false)
        try await manager.setConnectOnDemand(true)
    }

    /// A save the system refuses throws and leaves the profile as it was, so the same change is tried again next time.
    @Test
    func aRefusedSaveThrowsAndIsTriedAgain() async throws {
        let profile = FakeTunnelProfile(name: "Xray", providerBundleID: "com.example.vpn.v2ray-ne", status: .connected)
        profile.isOnDemandEnabled = true
        profile.saveError = NSError(domain: "NEVPNErrorDomain", code: 5)
        let manager = makeManager([profile]).manager

        await #expect {
            try await manager.setConnectOnDemand(false)
        } throws: { error in
            if case .addTunnelFailed = error as? TunnelsServiceError { return true }
            return false
        }
        #expect(profile.isOnDemandEnabled)
        #expect(profile.isEnabled)

        profile.saveError = nil
        try await manager.setConnectOnDemand(false)
        #expect(!profile.isOnDemandEnabled)
        #expect(profile.saves == 2)
    }

    // MARK: Helpers

    private func withConfigurationFilesOfItsOwn(_ body: () async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await TunnelConfigDirectories.$homeDirectoryOverride.withValue(directory) {
            try await body()
        }
    }

    /// A manager over a service of fake profiles, those it makes too, that report their status changes to it; every wait
    /// ends at once.
    private func makeManager(
        _ profiles: [FakeTunnelProfile],
        isConnectOnDemandEnabled: Bool = true
    ) -> (manager: TunnelManager, store: FakeTunnelProfileStore) {
        let store = FakeTunnelProfileStore()
        store.profiles = profiles
        let service = TunnelsService(tunnelProviders: profiles, store: store, clock: StepClock())
        profiles.forEach { $0.onStatusChange = { [weak service] in service?.profileStatusDidChange($0) } }
        store.onMake = { [weak service] made in
            made.onStatusChange = { [weak service] in service?.profileStatusDidChange($0) }
        }
        let settings = FakeTunnelSettings(isConnectOnDemandEnabled: isConnectOnDemandEnabled)
        let manager = TunnelManager(settings: settings, configuration: configuration)
        manager.attach(service)
        return (manager, store)
    }

    /// A node of the engine's, past every check a start makes.
    private static func credentials(for engine: TunnelProtocolID) -> ConnectionCredentials {
        let uid = "11111111-2222-3333-4444-555555555555"
        return switch engine {
        case .wireGuard:
            ConnectionCredentials(
                nodeType: .wireguard,
                endpoint: .wireGuard(WireGuardEndpoint(
                    host: "203.0.113.10", port: 51820, clientAddress: "10.10.0.2",
                    peerPublicKey: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
                )),
                privateKey: "WAmgVYXkbT2bCtdcDwolI88/iqlDu4tf4B9Bl6qaJ0U="
            )
        case .xray:
            ConnectionCredentials(
                nodeType: .v2ray,
                endpoint: .v2ray(V2RayNodeEndpoint(
                    host: "203.0.113.20", inbounds: [V2RayInbound(port: 8443, proxyProtocol: .vmess, transport: .grpc)]
                )),
                uid: uid
            )
        case .hysteria:
            ConnectionCredentials(
                nodeType: .hysteria,
                endpoint: .hysteria(HysteriaEndpoint(host: "203.0.113.30", port: 443)),
                uid: uid
            )
        }
    }
}

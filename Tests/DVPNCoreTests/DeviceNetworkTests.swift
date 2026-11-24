//
//  DeviceNetworkTests.swift
//  DVPNSDK
//

@testable import DVPNTunnel
import Network
import Testing

/// The device's own network, read past the VPN from one path per interface type: offline only when no type can carry
/// traffic, and another network only when the interface in use changes. What the system reports with a VPN up shows
/// only on a real device; these tests pin how the reports are read.
struct DeviceNetworkTests {
    private let wifi = DevicePath.Interface(name: "en0", type: .wifi)
    private let cellular = DevicePath.Interface(name: "pdp_ip0", type: .cellular)
    private let vpn = DevicePath.Interface(name: "utun3", type: .other)

    /// One report per watched type, in their order; wired is unsatisfied, as on a phone.
    private func paths(wifi: DevicePath, cellular: DevicePath) -> [DevicePath] {
        [wifi, DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []), cellular]
    }

    /// A VPN up over Wi-Fi: the Wi-Fi path is satisfied, and is named by its own interface even when it lists the
    /// VPN's first.
    @Test
    func theVPNUpOverWiFiIsOnlineOnWiFi() {
        let reports = paths(
            wifi: DevicePath(type: .wifi, status: .satisfied, interfaces: [vpn, wifi]),
            cellular: DevicePath(type: .cellular, status: .unsatisfied, interfaces: [])
        )
        #expect(DeviceNetwork(reports) == .online(interface: "wifi en0"))
    }

    /// Wi-Fi gone with the VPN still up and no cellular: every path is unsatisfied, whatever the VPN's interface does.
    @Test
    func wiFiGoneWithTheVPNUpIsOffline() {
        let reports = paths(
            wifi: DevicePath(type: .wifi, status: .unsatisfied, interfaces: [vpn]),
            cellular: DevicePath(type: .cellular, status: .unsatisfied, interfaces: [])
        )
        #expect(DeviceNetwork(reports) == .offline)
    }

    /// Wi-Fi comes first when both are up; a satisfied path wins over one that needs a connection first (a radio
    /// waking), which is still online, as the API's transport tries it.
    @Test
    func theInterfaceInUseIsTheFirstSatisfiedPath() {
        let wifiUp = DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi])
        let wifiWaking = DevicePath(type: .wifi, status: .requiresConnection, interfaces: [wifi])
        let cellularUp = DevicePath(type: .cellular, status: .satisfied, interfaces: [cellular])
        let cellularWaking = DevicePath(type: .cellular, status: .requiresConnection, interfaces: [cellular])
        let wifiGone = DevicePath(type: .wifi, status: .unsatisfied, interfaces: [])

        #expect(DeviceNetwork(paths(wifi: wifiUp, cellular: cellularUp)) == .online(interface: "wifi en0"))
        #expect(DeviceNetwork(paths(wifi: wifiWaking, cellular: cellularUp)) == .online(interface: "cellular pdp_ip0"))
        #expect(DeviceNetwork(paths(wifi: wifiGone, cellular: cellularWaking)) == .online(interface: "cellular pdp_ip0"))
    }

    /// Nothing is reported until every type and the default path have reported once: a launch on cellular whose Wi-Fi
    /// path reports first does not read offline, then online.
    @Test
    func aLaunchOnCellularDoesNotReadOfflineFirst() async {
        let networks = await networks(from: [
            DevicePath(type: .wifi, status: .unsatisfied, interfaces: []),
            DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .satisfied, interfaces: [cellular]),
            DevicePath(type: nil, status: .satisfied, interfaces: [cellular]),
        ])
        #expect(networks == [.online(interface: "cellular pdp_ip0")])
    }

    /// The first reading waits for the default path too, and reads online only once it is not unsatisfied.
    @Test
    func theFirstReadingWaitsForTheDefaultPath() async {
        let scoped = [
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
        ]
        let defaultDown = DevicePath(type: nil, status: .unsatisfied, interfaces: [wifi])
        let defaultUp = DevicePath(type: nil, status: .satisfied, interfaces: [wifi])

        #expect(await networks(from: scoped).isEmpty)
        #expect(await networks(from: scoped + [defaultDown]) == [.offline])
        #expect(await networks(from: scoped + [defaultDown, defaultUp]) == [.offline, .online(interface: "wifi en0")])
    }

    /// As a network returns, its scoped path can be satisfied a moment before the default path, which the API's
    /// transport goes by: online only once the default path is not unsatisfied, so the first request does not fail at
    /// once as offline.
    @Test
    func aReturningNetworkIsOnlineOnlyOnceTheDefaultPathIs() async {
        let returning = [
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
            DevicePath(type: nil, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: nil, status: .unsatisfied, interfaces: []),
            DevicePath(type: .wifi, status: .unsatisfied, interfaces: []),
            DevicePath(type: nil, status: .unsatisfied, interfaces: [wifi]),
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
        ]
        let back = DevicePath(type: nil, status: .satisfied, interfaces: [wifi])

        #expect(await networks(from: returning) == [.online(interface: "wifi en0"), .offline])
        #expect(await networks(from: returning + [back]) == [.online(interface: "wifi en0"), .offline, .online(interface: "wifi en0")])
    }

    /// Once online, only the scoped paths read offline: the default path unsatisfied alone, or needing a connection
    /// (a VPN coming up), changes nothing.
    @Test
    func whileOnlineTheDefaultPathAloneNeverReadsOffline() async {
        let networks = await networks(from: [
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
            DevicePath(type: nil, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: nil, status: .unsatisfied, interfaces: []),
            DevicePath(type: nil, status: .requiresConnection, interfaces: [vpn, wifi]),
        ])
        #expect(networks == [.online(interface: "wifi en0")])
    }

    /// Reports that name the same network are folded into one; Wi-Fi to cellular is another network; offline only once
    /// both are gone.
    @Test
    func repeatedReportsAreFoldedAndAnotherInterfaceIsAnotherNetwork() async {
        let networks = await networks(from: [
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: .wiredEthernet, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
            DevicePath(type: nil, status: .satisfied, interfaces: [wifi]),
            DevicePath(type: .cellular, status: .satisfied, interfaces: [cellular]),
            DevicePath(type: .wifi, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
            DevicePath(type: .cellular, status: .unsatisfied, interfaces: []),
            DevicePath(type: .wifi, status: .satisfied, interfaces: [wifi]),
        ])
        #expect(networks == [
            .online(interface: "wifi en0"),
            .online(interface: "cellular pdp_ip0"),
            .offline,
            .online(interface: "wifi en0"),
        ])
    }

    private func networks(from reports: [DevicePath]) async -> [DeviceNetwork] {
        let (paths, report) = AsyncStream<DevicePath>.makeStream()
        reports.forEach { report.yield($0) }
        report.finish()

        var networks: [DeviceNetwork] = []
        for await network in DeviceNetwork.changes(of: paths) {
            networks.append(network)
        }
        return networks
    }
}

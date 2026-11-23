//
//  DeviceNetworkTests.swift
//  DVPNSDK
//

@testable import DVPNTunnel
import Network
import Testing

/// The device's own network, the VPN's interface left out: offline only when no other interface can carry traffic, and
/// another network only when the interface in use changes.
struct DeviceNetworkTests {
    private let wifi = DevicePath.Interface(name: "en0", type: .wifi)
    private let cellular = DevicePath.Interface(name: "pdp_ip0", type: .cellular)
    private let vpn = DevicePath.Interface(name: "utun3", type: .other)

    /// The interface in use is the path's first: a second one in reserve is not another network.
    @Test
    func aSatisfiedPathIsOnlineOnItsFirstInterface() {
        #expect(DeviceNetwork(DevicePath(status: .satisfied, interfaces: [wifi, cellular])) == .online(interface: "wifi en0"))
    }

    @Test
    func anUnsatisfiedPathIsOffline() {
        #expect(DeviceNetwork(DevicePath(status: .unsatisfied, interfaces: [])) == .offline)
    }

    /// A path that needs a connection first (a radio waking) is tried, as the API's transport does: online.
    @Test
    func aPathThatRequiresAConnectionIsOnline() {
        #expect(DeviceNetwork(DevicePath(status: .requiresConnection, interfaces: [cellular])) == .online(interface: "cellular pdp_ip0"))
    }

    /// The VPN's own interface never counts, even in a report that names it: the monitor leaves it out, and so does
    /// the mapping.
    @Test
    func theVPNsInterfaceNeverCounts() {
        #expect(DeviceNetwork(DevicePath(status: .satisfied, interfaces: [vpn, wifi])) == .online(interface: "wifi en0"))
        #expect(DeviceNetwork(DevicePath(status: .satisfied, interfaces: [vpn])) == .offline)
    }

    /// Reports that name the same network are folded into one; another interface in use is another network.
    @Test
    func repeatedReportsAreFoldedAndAnotherInterfaceIsAnotherNetwork() async {
        let (paths, report) = AsyncStream<DevicePath>.makeStream()
        let reports = [
            DevicePath(status: .satisfied, interfaces: [wifi]),
            DevicePath(status: .satisfied, interfaces: [wifi, cellular]),
            DevicePath(status: .satisfied, interfaces: [wifi]),
            DevicePath(status: .satisfied, interfaces: [cellular]),
            DevicePath(status: .unsatisfied, interfaces: []),
            DevicePath(status: .unsatisfied, interfaces: []),
            DevicePath(status: .satisfied, interfaces: [cellular]),
        ]
        reports.forEach { report.yield($0) }
        report.finish()

        var networks: [DeviceNetwork] = []
        for await network in DeviceNetwork.changes(of: paths) {
            networks.append(network)
        }

        #expect(networks == [
            .online(interface: "wifi en0"),
            .online(interface: "cellular pdp_ip0"),
            .offline,
            .online(interface: "cellular pdp_ip0"),
        ])
    }
}

//
//  DeviceNetwork.swift
//  DVPNSDK
//

import Foundation
import Network

// MARK: - DeviceNetwork

/// The device's own network, the VPN's interface left out: whether the device is offline, and which interface it uses
/// otherwise, so another interface in use (Wi-Fi to cellular) reads as another network.
public enum DeviceNetwork: Equatable, Sendable {
    case offline
    /// `interface` names the interface in use by its type and name, as "wifi en0".
    case online(interface: String)

    /// The network a path report describes. Only an unsatisfied path, or one with no interface but the VPN's or the
    /// loopback, is offline: a path that needs a connection first (a radio waking) is tried.
    init(_ path: DevicePath) {
        guard path.status != .unsatisfied, let interface = path.interfaces.first(where: \.isDevicesOwn) else {
            self = .offline
            return
        }
        self = .online(interface: interface.label)
    }

    /// The networks `paths` describe, a report that names the same network as the one before it left out.
    static func changes(of paths: AsyncStream<DevicePath>) -> AsyncStream<DeviceNetwork> {
        AsyncStream { continuation in
            let task = Task {
                var last: DeviceNetwork?
                for await path in paths {
                    let network = DeviceNetwork(path)
                    guard network != last else { continue }
                    last = network
                    continuation.yield(network)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - DevicePath

/// What a path report says, in the terms `DeviceNetwork` reads: the system's monitor at run time, values in tests.
struct DevicePath: Equatable, Sendable {
    struct Interface: Equatable, Sendable {
        let name: String
        let type: NWInterface.InterfaceType

        /// Not the VPN's own interface (`other`) or the loopback.
        var isDevicesOwn: Bool {
            type != .other && type != .loopback
        }

        var label: String {
            switch type {
            case .wifi: "wifi \(name)"
            case .cellular: "cellular \(name)"
            case .wiredEthernet: "wired \(name)"
            case .loopback, .other: name
            @unknown default: name
            }
        }
    }

    let status: NWPath.Status
    /// In the system's order of preference: the first is the one in use.
    let interfaces: [Interface]

    private static let queue = DispatchQueue(label: "com.dvpnsdk.device-network")

    /// The system's reports for paths that leave the VPN's interface out, the current one first.
    static func monitored() -> AsyncStream<DevicePath> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
            monitor.pathUpdateHandler = { path in
                continuation.yield(DevicePath(
                    status: path.status,
                    interfaces: path.availableInterfaces.map { Interface(name: $0.name, type: $0.type) }
                ))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: queue)
        }
    }
}

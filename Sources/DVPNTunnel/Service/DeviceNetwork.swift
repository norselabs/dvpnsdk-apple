//
//  DeviceNetwork.swift
//  DVPNSDK
//

import Foundation
import Network

// MARK: - DeviceNetwork

/// The device's own network, read past the VPN: whether the device is offline, and which interface it uses otherwise,
/// so another interface in use (Wi-Fi to cellular) reads as another network.
public enum DeviceNetwork: Equatable, Sendable {
    case offline
    /// `interface` names the interface in use by its type and name, as "wifi en0".
    case online(interface: String)

    /// The network the latest report of each watched type describes, `paths` in `DevicePath.watchedTypes`' order. The
    /// first satisfied path holds the interface in use; with none, the first that needs a connection first (a radio
    /// waking) is tried, as the API's transport does. Offline only when no path is either.
    init(_ paths: [DevicePath]) {
        guard let path = paths.first(where: { $0.status == .satisfied })
            ?? paths.first(where: { $0.status == .requiresConnection })
        else {
            self = .offline
            return
        }
        self = .online(interface: path.interfaceInUse)
    }

    /// The network the latest reports describe, read after `previous`: as `init(_:)` reads the scoped paths, but from
    /// offline, or before the first reading, online only once `defaultPath` is not unsatisfied too. The API's transport
    /// refuses every request while the default path is unsatisfied, and as a network returns that path can trail a
    /// scoped one by a moment, so a request made then fails at once. Once online, the scoped paths alone read offline:
    /// a moment of the default path unsatisfied is never taken for a lost network.
    init(_ paths: [DevicePath], defaultPath: DevicePath, after previous: DeviceNetwork?) {
        let isComingOnline = previous == nil || previous == .offline
        self = isComingOnline && defaultPath.status == .unsatisfied ? .offline : DeviceNetwork(paths)
    }

    /// The networks `reports` describe: nothing until every watched type and the default path have reported once, so a
    /// launch on cellular does not read offline first; then each change, a report that names the same network as the
    /// one before left out.
    static func changes(of reports: AsyncStream<DevicePath>) -> AsyncStream<DeviceNetwork> {
        AsyncStream { continuation in
            let task = Task {
                var latest = [DevicePath?](repeating: nil, count: DevicePath.watchedTypes.count)
                var defaultPath: DevicePath?
                var last: DeviceNetwork?
                for await path in reports {
                    if let type = path.type {
                        guard let index = DevicePath.watchedTypes.firstIndex(of: type) else { continue }
                        latest[index] = path
                    } else {
                        defaultPath = path
                    }
                    let paths = latest.compactMap(\.self)
                    guard paths.count == latest.count, let defaultPath else { continue }
                    let network = DeviceNetwork(paths, defaultPath: defaultPath, after: last)
                    guard network != last else { continue }
                    last = network
                    logger.notice("Device network: \(network.logLine, privacy: .public)")
                    continuation.yield(network)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private var logLine: String {
        switch self {
        case .offline: "offline"
        case let .online(interface): "online on \(interface)"
        }
    }
}

// MARK: - DevicePath

/// What one path report says, in the terms `DeviceNetwork` reads: the system's monitors at run time, values in tests.
struct DevicePath: Equatable, Sendable {
    struct Interface: Equatable, Sendable {
        let name: String
        let type: NWInterface.InterfaceType
    }

    /// The device's own interface types, one path each, in the order the interface in use is chosen.
    static let watchedTypes: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet, .cellular]

    /// The interface type the path is scoped to; nil for the default path, which any interface can carry, the VPN's
    /// too.
    let type: NWInterface.InterfaceType?
    let status: NWPath.Status
    /// In the system's order of preference.
    let interfaces: [Interface]

    /// The interface in use, as "wifi en0": the first listed of the path's own type, since a scoped path may also list
    /// the VPN's.
    var interfaceInUse: String {
        let word = type.map(Self.word(for:)) ?? "default"
        guard let name = interfaces.first(where: { $0.type == type })?.name else { return word }
        return "\(word) \(name)"
    }

    private static let queue = DispatchQueue(label: "com.dvpnsdk.device-network")

    /// The system's reports for one path per watched type, the current ones first. A path scoped to an interface type
    /// is not routed through the VPN, so the device's own network reads online with a VPN up, and a network that is
    /// gone leaves every scoped path unsatisfied. The default path's reports come too, with no type: the API's transport
    /// goes by its status. Every report is logged, so a log shows what the system says beside what the watch decided.
    static func monitored() -> AsyncStream<DevicePath> {
        AsyncStream { continuation in
            let scoped = watchedTypes.map { type in
                let monitor = NWPathMonitor(requiredInterfaceType: type)
                monitor.pathUpdateHandler = { path in
                    logger.notice("Device network: \(Self.word(for: type), privacy: .public) path \(Self.describe(path), privacy: .public)")
                    continuation.yield(DevicePath(type: type, path))
                }
                return monitor
            }
            let unscoped = NWPathMonitor()
            unscoped.pathUpdateHandler = { path in
                logger.notice("Device network: default path \(Self.describe(path), privacy: .public)")
                continuation.yield(DevicePath(type: nil, path))
            }
            let monitors = scoped + [unscoped]
            continuation.onTermination = { _ in monitors.forEach { $0.cancel() } }
            monitors.forEach { $0.start(queue: queue) }
        }
    }

    /// "satisfied: other utun3, wifi en0", or "unsatisfied (notAvailable): no interface".
    private static func describe(_ path: NWPath) -> String {
        let status = path.status == .unsatisfied ? "unsatisfied (\(path.unsatisfiedReason))" : "\(path.status)"
        let interfaces = path.availableInterfaces.map { "\(word(for: $0.type)) \($0.name)" }
        return "\(status): \(interfaces.isEmpty ? "no interface" : interfaces.joined(separator: ", "))"
    }

    private static func word(for type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: "wifi"
        case .cellular: "cellular"
        case .wiredEthernet: "wired"
        case .loopback: "loopback"
        case .other: "other"
        @unknown default: "unknown"
        }
    }
}

extension DevicePath {
    init(type: NWInterface.InterfaceType?, _ path: NWPath) {
        self.init(type: type, status: path.status, interfaces: path.availableInterfaces.map { Interface(name: $0.name, type: $0.type) })
    }
}

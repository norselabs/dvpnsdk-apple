//
//  DNSServerType.swift
//  DVPNSDK
//

import Foundation

// MARK: - DNSServerType

public enum DNSServerType: String, CaseIterable, Sendable {
    case cloudflare
    case google

    public var address: String {
        switch self {
        case .cloudflare:
            return "1.1.1.1, 1.0.0.1"
        case .google:
            return "8.8.8.8, 8.8.4.4"
        }
    }

    /// Quad9's resolvers. Quad9 is no longer a provider here: it refuses every lookup that leaves through an exit in
    /// France (extended DNS error 18, "Service unavailable due to French legal constraints"), over plain DNS, TLS and
    /// HTTPS alike, so names fail to resolve through any exit there. What an earlier version stored can still name them
    /// (the proxy engines' resolvers, a WireGuard profile) until the host app connects again, so they count as the
    /// default provider's.
    static let removedQuad9Addresses: Set<String> = ["9.9.9.9", "149.112.112.112"]

    public var addresses: [String] {
        address.splitToArray(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Where the provider answers DNS over HTTPS at `address`, one of its `addresses`: a URL with no host name.
    package func dnsOverHTTPSURL(at address: String) -> String {
        "https://\(address)/dns-query"
    }

    public static var `default`: DNSServerType {
        .cloudflare
    }

    /// The provider `servers` belong to: each of them is one of its resolvers. Nil for no server, and for servers that
    /// are not one provider's, as a configuration of an app's own making can name. Quad9's resolvers, stored before
    /// it was removed, belong to the default provider (`removedQuad9Addresses`).
    package init?(servers: [String]) {
        guard !servers.isEmpty else { return nil }
        if let provider = Self.allCases.first(where: { servers.allSatisfy($0.addresses.contains) }) {
            self = provider
        } else if servers.allSatisfy(Self.removedQuad9Addresses.contains) {
            self = .default
        } else {
            return nil
        }
    }
}

// MARK: - Codable

extension DNSServerType: Codable {}

// MARK: - TunnelSettingsProviding

/// The tunnel layer's view of the app's settings storage.
public protocol TunnelSettingsProviding: AnyObject, Sendable {
    var selectedDNS: DNSServerType { get }
    /// Obfuscation: split the TLS ClientHello of Xray connections (Xray-core `fragment`, see `XObfuscation`). No
    /// effect on the other engines: AmneziaWG is obfuscated by design and a Hysteria 2 node dictates its own
    /// Salamander obfuscation.
    var isObfuscationEnabled: Bool { get }
    /// Connect On Demand: whether a start turns the system's on-demand on, so the system brings the tunnel back after
    /// it drops. Off, a start enables the profile with on-demand off, and a tunnel that drops stays down. Read at every
    /// start, a restart included; `TunnelManager.setConnectOnDemand(_:)` applies a change to the saved profile.
    var isConnectOnDemandEnabled: Bool { get }
}

public extension TunnelSettingsProviding {
    var isObfuscationEnabled: Bool { false }
    var isConnectOnDemandEnabled: Bool { true }
}

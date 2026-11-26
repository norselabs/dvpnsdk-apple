//
//  WireGuardPacketTunnelProvider.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNWireGuardCore
import Foundation
import NetworkExtension
import os
import WireGuardKit

/// Base packet tunnel provider for the WireGuard network extension.
/// The extension target only subclasses it:
/// `final class PacketTunnelProvider: WireGuardPacketTunnelProvider {}`
open class WireGuardPacketTunnelProvider: NEPacketTunnelProvider {
    private lazy var adapter: WireGuardAdapter = .init(
        with: self,
        dnsSettings: { Self.dnsSettings(servers: $0) },
        logHandler: { [weak self] logLevel, message in
            self?.adapterLog(level: logLevel, message: message)
        }
    )

    /// The tunnel's resolvers, for the adapter: DNS over HTTPS to the provider the configuration's DNS servers belong
    /// to, at one of its addresses (`DNSServerType.dnsOverHTTPSSettings(servers:in:)`). Nil for servers of no
    /// provider, which the adapter keeps as plain DNS. A line in the log says which.
    static func dnsSettings(servers: [String], in defaults: UserDefaults = .shared) -> NEDNSSettings? {
        guard let settings = DNSServerType.dnsOverHTTPSSettings(servers: servers, in: defaults) else {
            logger.notice("DNS: plain, the servers are of no provider")
            return nil
        }
        logger.notice("DNS: over HTTPS at \(settings.serverURL?.host() ?? "no host", privacy: .public)")
        return settings
    }

    /// Whether the app announced that the coming stop follows a failure (`ExtensionLogFile.failedStopNotice`).
    private let stopFollowsFailure = OSAllocatedUnfairLock(initialState: false)
    /// When the tunnel came up, for `TunnelStartDate.request`.
    private let startRecord = TunnelStartRecord()

    /// Redirect adapter log lines by overriding this in a subclass.
    open func adapterLog(level: WireGuardLogLevel, message: String) {
        // Info, not debug: these lines (resolved endpoint, network settings, backend handle, first
        // handshake, Go engine errors) are the only view into the engine without attaching a debugger.
        switch level {
        case .error:
            logger.error("Adapter: \(message, privacy: .public)")
        default:
            logger.info("Adapter: \(message, privacy: .public)")
        }
    }

    override open nonisolated(nonsending) func startTunnel(options: [String: NSObject]? = nil) async throws {
        logger.debug("PacketTunnelProvider: Starting tunnel with file-based storage")
        let activationAttemptId = options?["activationAttemptId"] as? String

        logger.info("Starting tunnel from the: \(activationAttemptId == nil ? "OS directly" : "app", privacy: .public)")

        guard let tunnelProviderProtocol = protocolConfiguration as? NETunnelProviderProtocol else {
            logger.error("Protocol configuration is not NETunnelProviderProtocol")
            throw PacketTunnelProviderError.savedProtocolConfigurationIsInvalid
        }

        // This will now load from file storage if available
        guard let tunnelConfiguration = tunnelProviderProtocol.asTunnelConfiguration() else {
            logger.error("failed due to: \(PacketTunnelProviderError.savedProtocolConfigurationIsInvalid, privacy: .public)")
            throw PacketTunnelProviderError.savedProtocolConfigurationIsInvalid
        }

        let host = tunnelConfiguration.peers.first?.endpoint.map { "\($0.host)" }
        logger.notice("\(NodeAddressStore.startLine(host: host), privacy: .public)")
        do {
            if let host { try await NodeAddress.refuseNonPublic(host) }
        } catch {
            logger.error("\(error.logDescription, privacy: .public)")
            ExtensionLogFile.dump()
            throw error
        }
        // On every platform, for `TunnelManager.connectedNode()`. Before the tunnel's interface appears, so the macOS
        // split-tunnel proxy sees both together; the node it connects to is left out of the proxy. The host is recorded
        // as written, a name included, unlike the proxy engines' resolved addresses: WireGuardKit resolves the endpoint
        // itself and does not expose the address it dials, so the split-tunnel proxy looks a name up again.
        TunnelStateStore.record(isUp: true, server: host)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                adapter.start(tunnelConfiguration: tunnelConfiguration) { adapterError in
                    if let adapterError {
                        continuation.resume(throwing: adapterError)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            TunnelStateStore.record(isUp: false)
            ExtensionLogFile.dump()
            if let adapterError = error as? WireGuardAdapterError { throw Self.map(adapterError) }
            throw error
        }
        startRecord.tunnelStarted()

        logger.info("Tunnel interface is \(self.adapter.interfaceName ?? "unknown", privacy: .public)")
    }

    override open nonisolated(nonsending) func stopTunnel(with reason: NEProviderStopReason) async {
        logger.info("Stopping tunnel")
        TunnelStateStore.record(isUp: false)
        startRecord.tunnelStopped()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            adapter.stop { error in
                if let error {
                    logger.error("Failed to stop WireGuard adapter: \(error.logDescription, privacy: .public)")
                }
                continuation.resume()
            }
        }
        if stopFollowsFailure.withLock({ $0 }) || ExtensionLogFile.isWritten(after: reason) {
            ExtensionLogFile.dump()
        }
    }

    /// Answers `ExtensionLogFile.failedStopNotice`, which makes the coming stop write the log file,
    /// `TunnelStartDate.request` with when the tunnel came up, and `[0]` with the runtime configuration (the handshake
    /// probe).
    override open nonisolated(nonsending) func handleAppMessage(_ messageData: Data) async -> Data? {
        if messageData == TunnelStartDate.request {
            return startRecord.answer
        }
        if messageData == ExtensionLogFile.failedStopNotice {
            stopFollowsFailure.withLock { $0 = true }
            logger.info("The coming stop follows a failure: it writes the log file")
            return messageData
        }
        guard messageData.count == 1, messageData[0] == 0 else { return nil }

        let settings = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            adapter.getRuntimeConfiguration { continuation.resume(returning: $0) }
        }
        return settings?.data(using: .utf8)
    }

    private static func map(_ error: WireGuardAdapterError) -> PacketTunnelProviderError {
        switch error {
        case .cannotLocateTunnelFileDescriptor:
            logger.error("Starting tunnel failed: could not determine file descriptor")
            return .couldNotDetermineFileDescriptor

        case let .dnsResolution(dnsErrors):
            let hostnamesWithDnsResolutionFailure = dnsErrors.map(\.address)
                .joined(separator: ", ")
            logger.error("DNS resolution failed for the following hostnames: \(hostnamesWithDnsResolutionFailure, privacy: .public)")
            return .dnsResolutionFailure

        case let .setNetworkSettings(error):
            logger.error("Starting tunnel failed with setTunnelNetworkSettings returning \(error.logDescription, privacy: .public)")
            return .couldNotSetNetworkSettings

        case let .startWireGuardBackend(errorCode):
            logger.error("Starting tunnel failed with wgTurnOn returning \(errorCode, privacy: .public)")
            return .couldNotStartBackend

        case .invalidState:
            logger.error("Starting tunnel failed: adapter is already started")
            return .adapterInvalidState
        }
    }
}

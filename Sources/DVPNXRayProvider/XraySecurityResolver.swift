//
//  XraySecurityResolver.swift
//  DVPNSDK
//

import DVPNCoreKit
import DVPNXRayCore
import os

// MARK: - XraySecurityResolver

/// Resolves `XSecurity.autodetect` right before Xray-core starts: a handshake with the node decides
/// between TLS pinned to the certificate the node presented and plaintext. Other cases pass through.
///
/// A handshake that does not complete (refused, reset, TLS alert, timeout; a missing network is waited for until the
/// timeout) is tried once more, so one lost handshake does not start a TLS node in plaintext. When the second does not
/// complete either, the node is taken as plaintext; Xray then reports the connection error if
/// the node was in fact TLS-only.
enum XraySecurityResolver {
    /// Handshakes with `host:port`, sending `serverName` as SNI when there is one, and returns the leaf's pin.
    typealias Probe = @Sendable (_ host: String, _ port: Int, _ serverName: String?) async throws -> String

    static func resolve(
        _ model: XConfigurationModel,
        probe: Probe = { try await TLSLeafProbe.observeLeafSHA256(host: $0, port: $1, serverName: $2) }
    ) async -> XConfigurationModel {
        guard case let .autodetect(tls) = model.security else { return model }
        let host = model.outbound.address
        let port = model.outbound.port
        let serverName = tls.serverName.isEmpty ? nil : tls.serverName
        var resolved = model
        do {
            let pin: String
            do {
                pin = try await probe(host, port, serverName)
            } catch {
                // A cancelled start runs no second handshake.
                if Task.isCancelled { throw error }
                logger.notice("No TLS handshake (\(error.logDescription, privacy: .public)); trying once more")
                pin = try await probe(host, port, serverName)
            }
            var pinned = tls
            pinned.pinnedPeerCertSha256 = pin
            resolved.security = .tls(pinned)
            logger.notice("TLS detected on \(host, privacy: .public):\(port, privacy: .public); pinned leaf \(pin, privacy: .public)")
        } catch {
            resolved.security = .none
            logger.notice(
                "No TLS (\(error.logDescription, privacy: .public)); using plaintext"
            )
        }
        return resolved
    }
}

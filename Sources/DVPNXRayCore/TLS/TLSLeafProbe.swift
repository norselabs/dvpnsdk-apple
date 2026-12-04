//
//  TLSLeafProbe.swift
//  DVPNSDK
//

import CryptoKit
import DVPNCoreKit
import Foundation
import Network
import os
import Security

// MARK: - CertificatePin

enum CertificatePin {
    /// Lowercase hex SHA-256 of a certificate's DER bytes: the format of Xray's `pinnedPeerCertSha256`
    /// (`sha256.Sum256(cert.Raw)` in Xray-core) and of `openssl x509 -outform DER | shasum -a 256`.
    static func sha256Hex(der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - TLSLeafProbe

/// One TLS handshake with a node, accepting any certificate, that reports the pin of the leaf certificate
/// the node presented. Runs inside the tunnel extension right before Xray-core dials the same node, and
/// sends what Xray's outbound sends (SNI, TLS 1.2+) so a server that serves several certificates presents the
/// same one to both. It offers ALPN h2 + http/1.1, the list Xray's fingerprint sends for gRPC and TCP; for
/// WebSocket and HTTPUpgrade Xray offers http/1.1 alone, which changes the protocol the server picks, not
/// the certificate a server chooses by SNI.
public enum TLSLeafProbe {
    /// The SDK writes no user text: `description` is for the log.
    public enum Error: Swift.Error, Equatable, Sendable, CustomStringConvertible {
        case invalidPort(host: String, port: Int)
        case timedOut(host: String, port: Int)
        case failed(host: String, port: Int, reason: String)
        case noCertificate(host: String, port: Int)

        public var description: String {
            switch self {
            case let .invalidPort(host, port):
                return "TLS probe of \(host):\(port): invalid port"
            case let .timedOut(host, port):
                return "TLS probe of \(host):\(port) timed out"
            case let .failed(host, port, reason):
                return "TLS probe of \(host):\(port) failed: \(reason)"
            case let .noCertificate(host, port):
                return "TLS probe of \(host):\(port): the server presented no certificate"
            }
        }
    }

    /// Handshakes with `host:port` and returns the SHA-256 pin of the presented leaf certificate.
    /// - Parameters:
    ///   - serverName: SNI to send when it is a host name; IP literals and empty strings send no SNI, like Xray.
    ///   - timeout: Overall deadline for connect + handshake.
    public static func observeLeafSHA256(
        host: String,
        port: Int,
        serverName: String? = nil,
        timeout: TimeInterval = 3
    ) async throws -> String {
        guard (1 ... 65535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw Error.invalidPort(host: host, port: port)
        }

        let tlsOptions = NWProtocolTLS.Options()
        let securityOptions = tlsOptions.securityProtocolOptions
        if let serverName, !serverName.isEmpty, !isIPLiteral(serverName) {
            serverName.withCString { sec_protocol_options_set_tls_server_name(securityOptions, $0) }
        }
        for alpn in ["h2", "http/1.1"] {
            alpn.withCString { sec_protocol_options_add_tls_application_protocol(securityOptions, $0) }
        }
        sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv12)

        let observedLeaf = OSAllocatedUnfairLock<String?>(initialState: nil)
        sec_protocol_options_set_verify_block(securityOptions, { _, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
                let pin = CertificatePin.sha256Hex(der: SecCertificateCopyData(leaf) as Data)
                observedLeaf.withLock { $0 = pin }
            }
            complete(true)
        }, DispatchQueue(label: "io.norselabs.dvpn.tls-leaf-probe.verify"))

        let parameters = NWParameters(tls: tlsOptions)
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = Int(timeout.rounded(.up))
            tcp.noDelay = true
        }

        let session = Session(connection: NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters))
        return try await withCheckedThrowingContinuation { continuation in
            session.begin(continuation: continuation, host: host, port: port, observedLeaf: observedLeaf, timeout: timeout)
        }
    }

    static func isIPLiteral(_ name: String) -> Bool {
        IPv4Address(name) != nil || IPv6Address(name) != nil
    }

    /// How a probe ends on a connection state, or nil while it goes on.
    static func outcome(
        of state: NWConnection.State,
        pathIsSatisfied: Bool,
        observedLeaf: String?,
        host: String,
        port: Int
    ) -> Result<String, any Swift.Error>? {
        switch state {
        case .ready:
            if let observedLeaf { return .success(observedLeaf) }
            return .failure(Error.noCertificate(host: host, port: port))
        case let .failed(error):
            return .failure(Error.failed(host: host, port: port, reason: error.logDescription))
        case let .waiting(error):
            // Without a network (a network change under way) the connection waits for one and then retries by
            // itself: the probe waits with it, within its timeout. On a working path, waiting follows a refusal.
            guard pathIsSatisfied else { return nil }
            return .failure(Error.failed(host: host, port: port, reason: error.logDescription))
        case .cancelled:
            return .failure(Error.failed(host: host, port: port, reason: "cancelled"))
        default:
            return nil
        }
    }
}

// MARK: - Session

private extension TLSLeafProbe {
    /// Owns the connection for one probe and resumes the continuation exactly once.
    /// `@unchecked`: the continuation is handed over under the lock; the connection and queue are immutable.
    final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, any Swift.Error>?
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "io.norselabs.dvpn.tls-leaf-probe")

        init(connection: NWConnection) {
            self.connection = connection
        }

        func begin(
            continuation: CheckedContinuation<String, any Swift.Error>,
            host: String,
            port: Int,
            observedLeaf: OSAllocatedUnfairLock<String?>,
            timeout: TimeInterval
        ) {
            lock.withLock { self.continuation = continuation }
            connection.stateUpdateHandler = { [self] state in
                let outcome = TLSLeafProbe.outcome(
                    of: state,
                    pathIsSatisfied: connection.currentPath?.status == .satisfied,
                    observedLeaf: observedLeaf.withLock { $0 },
                    host: host,
                    port: port
                )
                if let outcome {
                    finish(outcome)
                } else if case let .waiting(error) = state {
                    logger.notice("TLS probe of \(host, privacy: .public):\(port, privacy: .public) waits for a network (\(error.logDescription, privacy: .public))")
                }
            }
            connection.start(queue: queue)
            // The timeout runs on the connection's queue, serialized with its state handler.
            // swiftlint:disable:next no_gcd
            queue.asyncAfter(deadline: .now() + timeout) { [self] in
                finish(.failure(Error.timedOut(host: host, port: port)))
            }
        }

        private func finish(_ result: Result<String, any Swift.Error>) {
            let continuation = lock.withLock { () -> CheckedContinuation<String, any Swift.Error>? in
                defer { self.continuation = nil }
                return self.continuation
            }
            guard let continuation else { return }
            connection.cancel()
            continuation.resume(with: result)
        }
    }
}

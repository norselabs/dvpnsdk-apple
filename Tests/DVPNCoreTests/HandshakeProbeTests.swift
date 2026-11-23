//
//  HandshakeProbeTests.swift
//  DVPNSDK
//

@testable import DVPNTunnel
import Foundation
import Testing

struct HandshakeProbeTests {
    private let peer = """
    private_key=00
    listen_port=8686
    public_key=3b4a
    endpoint=203.0.113.10:51820
    """

    @Test
    func handshakeTimeMeansCompleted() {
        let configuration = peer + "\nlast_handshake_time_sec=1700000000\nlast_handshake_time_nsec=5\ntx_bytes=276\nrx_bytes=188\n"
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: configuration) == .completed)
    }

    @Test
    func receivedBytesCountAsHandshake() {
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: peer + "\nlast_handshake_time_sec=0\nrx_bytes=188\n") == .completed)
    }

    @Test
    func peerWithoutHandshakeIsPending() {
        let configuration = peer + "\nlast_handshake_time_sec=0\nlast_handshake_time_nsec=0\ntx_bytes=148\nrx_bytes=0\n"
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: configuration) == .pending)
    }

    /// A configuration without a peer never gets a handshake: the wait runs out and the start fails.
    @Test
    func configurationWithoutPeerIsPending() {
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: "private_key=00\nlisten_port=0\n") == .pending)
    }

    /// After a network change only a handshake made since counts, to the nanosecond the engine reports. Received
    /// bytes add up over the whole session, so they say nothing about the new network.
    @Test
    func sinceADateOnlyALaterHandshakeCounts() {
        let since = Date(timeIntervalSince1970: 1_790_000_050.5)
        let later = peer + "\nlast_handshake_time_sec=1790000050\nlast_handshake_time_nsec=700000000\nrx_bytes=188\n"
        let earlier = peer + "\nlast_handshake_time_sec=1790000050\nlast_handshake_time_nsec=100000000\nrx_bytes=188\n"
        let none = peer + "\nlast_handshake_time_sec=0\nrx_bytes=188\n"

        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: later, since: since) == .completed)
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: earlier, since: since) == .pending)
        #expect(TunnelContainer.handshakeProbe(runtimeConfiguration: none, since: since) == .pending)
    }
}

//
//  FakeTunnelProfile.swift
//  DVPNSDK
//

import DVPNCoreKit
@testable import DVPNTunnel
import Foundation
import NetworkExtension

// MARK: - FakeTunnelProfile

/// A VPN profile whose provider does what the test scripts, and reports each status change the way NetworkExtension's
/// notification does (`onStatusChange`).
@MainActor
final class FakeTunnelProfile: TunnelProfile {
    /// What one start attempt does.
    enum StartOutcome {
        /// The provider reaches `.connected`.
        case connect
        /// The provider stays `.connecting`.
        case stayConnecting
        /// The provider stops again (`.disconnected`).
        case fail
        /// `startTunnel` itself throws.
        case throwing(any Error)
    }

    var localizedDescription: String?
    var isEnabled = true
    var isOnDemandEnabled = false
    var onDemandRules: [NEOnDemandRule]?
    var protocolConfiguration: NEVPNProtocol?
    var connectionStatus: NEVPNStatus = .disconnected
    /// What the system's connection gives as the date it connected; the fake keeps it whatever the status.
    var connectedDate: Date?
    var hasProviderSession = true

    /// One outcome per attempt; the last one repeats.
    var startOutcomes: [StartOutcome] = [.connect]
    var saveError: (any Error)?
    /// The provider's answer to a message: for WireGuard, its runtime configuration.
    var messageAnswer: Data?
    /// Answers to particular messages, which `messageAnswer` gives for every other one (the start date, for instance).
    var answers: [Data: Data] = [:]
    /// Messages the provider never answers, as if it were stuck, until its tunnel stops.
    var unansweredMessages: [Data] = []
    /// A stop reports `.disconnecting` at once and `.disconnected` on a later turn of the main actor, as the system
    /// does, so a caller that does not wait for the stop is caught out.
    var reportsStopLater = false
    /// Runs when a start attempt begins, before its outcome (the extension recording why it failed, for instance).
    var onStart: (() -> Void)?
    /// Runs when a stop is asked for, before the provider reports `.disconnected`.
    var onStop: (() -> Void)?
    /// Runs on every save, before its outcome (the system starting the tunnel meanwhile, for instance).
    var onSave: (() -> Void)?
    /// Runs when a message reaches the provider, before its answer (a WireGuard handshake probe, for instance).
    var onMessage: (() -> Void)?
    var onStatusChange: ((FakeTunnelProfile) -> Void)?

    private(set) var saves = 0
    /// The extension each accepted save left the profile on, in order: what the system keeps.
    private(set) var savedProviderBundleIDs: [String?] = []
    private(set) var loads = 0
    private(set) var removals = 0
    private(set) var starts = 0
    private(set) var stops = 0
    /// Every message sent to the provider, in order.
    private(set) var messages: [Data] = []
    private var waitingSenders: [CheckedContinuation<Data?, Never>] = []

    init(name: String? = nil, providerBundleID: String? = nil, status: NEVPNStatus = .disconnected) {
        localizedDescription = name
        connectionStatus = status
        if let providerBundleID {
            let provider = NETunnelProviderProtocol()
            provider.providerBundleIdentifier = providerBundleID
            provider.serverAddress = name
            protocolConfiguration = provider
        }
    }

    func saveToPreferences() async throws {
        saves += 1
        onSave?()
        if let saveError { throw saveError }
        savedProviderBundleIDs.append(provider?.providerBundleIdentifier)
    }

    func loadFromPreferences() async throws {
        loads += 1
    }

    func removeFromPreferences() async throws {
        removals += 1
    }

    func startTunnel(activationAttemptID: String) throws {
        starts += 1
        onStart?()
        let outcome = startOutcomes.count > 1 ? startOutcomes.removeFirst() : startOutcomes.first ?? .connect
        switch outcome {
        case .connect:
            report(.connecting)
            report(.connected)
        case .stayConnecting:
            report(.connecting)
        case .fail:
            report(.connecting)
            report(.disconnected)
        case let .throwing(error):
            throw error
        }
    }

    func stopTunnel() {
        stops += 1
        onStop?()
        // A stopped provider answers nothing more: the system hands each sender still waiting nil.
        waitingSenders.forEach { $0.resume(returning: nil) }
        waitingSenders = []
        guard reportsStopLater else {
            report(.disconnected)
            return
        }
        report(.disconnecting)
        Task { @MainActor [weak self] in self?.report(.disconnected) }
    }

    func sendProviderMessage(_ message: Data) async throws -> Data? {
        messages.append(message)
        onMessage?()
        guard unansweredMessages.contains(message) else { return answers[message] ?? messageAnswer }
        return await withCheckedContinuation { waitingSenders.append($0) }
    }

    func report(_ status: NEVPNStatus) {
        connectionStatus = status
        onStatusChange?(self)
    }
}

// MARK: - FakeTunnelProfileStore

@MainActor
final class FakeTunnelProfileStore: TunnelProfileStore {
    var profiles: [FakeTunnelProfile] = []
    private(set) var made: [FakeTunnelProfile] = []
    var onMake: ((FakeTunnelProfile) -> Void)?

    func loadAllProfiles() async throws -> [any TunnelProfile] {
        profiles
    }

    func makeProfile() -> any TunnelProfile {
        let profile = FakeTunnelProfile()
        made.append(profile)
        onMake?(profile)
        return profile
    }
}

// MARK: - FakeTunnelSettings

final class FakeTunnelSettings: TunnelSettingsProviding {
    let selectedDNS: DNSServerType = .cloudflare
    let isConnectOnDemandEnabled: Bool

    init(isConnectOnDemandEnabled: Bool = true) {
        self.isConnectOnDemandEnabled = isConnectOnDemandEnabled
    }
}

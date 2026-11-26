//
//  TunnelStartDate.swift
//  DVPNSDK
//

import Foundation
import os

// MARK: - TunnelStartDate

/// When a provider's tunnel came up, in wall-clock time. The provider keeps it (`TunnelStartRecord`) and answers
/// `request` with it; `TunnelManager.connectedDate()` asks for it before it takes the system's date. The system's
/// `NEVPNConnection.connectedDate` moves later by the time the device slept since the connect, so a reader that
/// starts after a sleep would count the connection as shorter than it is.
package enum TunnelStartDate {
    /// The app's question to a running provider. A provider that does not know it answers nil.
    package static let request = Data("DVPN.TunnelStartDate.request".utf8)

    /// The provider's answer: the start as seconds since 1970, in text.
    package static func answer(_ date: Date) -> Data {
        Data(String(date.timeIntervalSince1970).utf8)
    }

    /// The start an answer gives; nil for no answer, or for one that is not a start (another message's answer).
    package static func date(from answer: Data?) -> Date? {
        guard let answer, let text = String(data: answer, encoding: .utf8), let seconds = TimeInterval(text),
              seconds.isFinite, seconds > 0
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

// MARK: - TunnelStartRecord

/// A provider's start, kept from the moment its tunnel is up until it stops, for `TunnelStartDate.request`.
package final class TunnelStartRecord: Sendable {
    private let start = OSAllocatedUnfairLock<Date?>(initialState: nil)

    package init() {}

    /// The tunnel is up: from now on the answer gives `date`.
    package func tunnelStarted(at date: Date = Date()) {
        start.withLock { $0 = date }
    }

    /// The tunnel stopped: no start until the next one.
    package func tunnelStopped() {
        start.withLock { $0 = nil }
    }

    /// The answer to `TunnelStartDate.request`: the start while the tunnel is up, else nil.
    package var answer: Data? {
        start.withLock { $0 }.map(TunnelStartDate.answer)
    }
}

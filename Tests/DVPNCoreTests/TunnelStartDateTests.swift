//
//  TunnelStartDateTests.swift
//  DVPNSDK
//

import DVPNCoreKit
import Foundation
import Testing

/// A provider keeps when its tunnel came up and answers the app's question with it; anything else in an answer gives no
/// start, so the app keeps the system's date.
struct TunnelStartDateTests {
    /// The answer gives back the start, to the fraction of a second.
    @Test
    func anAnswerGivesBackTheStart() {
        let start = Date(timeIntervalSince1970: 1_790_000_000.125)
        #expect(TunnelStartDate.date(from: TunnelStartDate.answer(start)) == start)
    }

    /// No answer, another message's answer (a WireGuard runtime configuration) or nonsense gives no start.
    @Test(arguments: [
        nil,
        Data("public_key=abc\nlast_handshake_time_sec=0\nrx_bytes=0\n".utf8),
        Data(),
        Data("nan".utf8),
        Data("-5".utf8),
    ])
    func anythingElseGivesNoStart(answer: Data?) {
        #expect(TunnelStartDate.date(from: answer) == nil)
    }

    /// The record answers only while the tunnel is up: nothing before the start, the start meanwhile, nothing after the
    /// stop, and the next start after the next one.
    @Test
    func theRecordAnswersOnlyWhileTheTunnelIsUp() {
        let record = TunnelStartRecord()
        let first = Date(timeIntervalSince1970: 1_790_000_000)
        let second = Date(timeIntervalSince1970: 1_790_000_600)
        #expect(record.answer == nil)

        record.tunnelStarted(at: first)
        #expect(TunnelStartDate.date(from: record.answer) == first)

        record.tunnelStopped()
        #expect(record.answer == nil)

        record.tunnelStarted(at: second)
        #expect(TunnelStartDate.date(from: record.answer) == second)
    }
}

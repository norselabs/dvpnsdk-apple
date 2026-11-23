//
//  ParkedClock.swift
//  DVPNSDK
//

import Foundation

/// A clock whose sleeps last until their task is cancelled: no timeout in the tunnel layer runs out by itself, so a
/// test decides when a wait ends (by the status it reports, a stop or a cancel).
final class ParkedClock: Clock, Sendable {
    typealias Instant = ContinuousClock.Instant

    var now: Instant { .now }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let (parked, release) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in parked {}
        } onCancel: {
            release.finish()
        }
        throw CancellationError()
    }
}

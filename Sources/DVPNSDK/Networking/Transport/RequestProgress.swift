//
//  RequestProgress.swift
//  DVPNSDK
//

import Foundation
import Synchronization

/// Whether an endpoint has started on one send of a request: begun its answer, or taken the request's body. URLSession
/// says so on the send's task, which this keeps as the task is created; an SNI mirror's send says so itself
/// (`markStarted(_:)`). The task shows an answer once its first bytes after the headers are in, and later still for one
/// without a content type, whose start URLSession reads to tell its type. `cancel()` stops the send, also one that has
/// not begun yet: its attempt ends with a `CancellationError`. Whether the request may have reached the endpoint at all,
/// its first bytes out even with no body taken, is known only once the send ends (`mayHaveLeft`).
final class RequestProgress: NSObject, URLSessionTaskDelegate, Sendable {
    /// How far an endpoint has got on the send: an answer begun is further than a body taken.
    enum Start: Comparable {
        /// It took the request's body, and has not begun its answer.
        case body
        case answer
    }

    private struct State {
        var isCancelled = false
        /// The send's task, once URLSession has created it.
        var task: URLSessionTask?
        /// Stops the send's own connection (an SNI mirror's).
        var stop: (@Sendable () -> Void)?
        /// How far the send said it got (an SNI mirror's).
        var markedStart: Start?
        /// The send's first bytes went out: URLSession's metrics say so once the send ends, an SNI mirror's send as
        /// it writes.
        var requestBegan = false
        /// URLSession delivered the send's metrics.
        var hasMetrics = false
    }

    private let state = Mutex(State())

    var start: Start? {
        state.withLock { state in
            if let markedStart = state.markedStart { return markedStart }
            guard let task = state.task else { return nil }
            if task.response != nil { return .answer }
            return task.countOfBytesSent > 0 ? .body : nil
        }
    }

    var hasStarted: Bool {
        start != nil
    }

    /// Whether the request may have reached the endpoint: it started, or its first bytes went out (the request line and
    /// headers count, which `start` cannot see). Known once the send ended: a send URLSession created and has given no
    /// metrics for may have, as nothing says otherwise. A send never created, or stopped before it began, has not.
    var mayHaveLeft: Bool {
        if hasStarted { return true }
        return state.withLock { state in
            state.requestBegan || (state.task != nil && !state.hasMetrics)
        }
    }

    /// The send was stopped: one that has not begun must not.
    var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    func cancel() {
        let (task, stop) = state.withLock { state in
            state.isCancelled = true
            return (state.task, state.stop)
        }
        task?.cancel()
        stop?()
    }

    /// The send's own connection, which `cancel()` stops: at once when the send was stopped already.
    func attach(stop: @escaping @Sendable () -> Void) {
        let isCancelled = state.withLock { state in
            state.stop = stop
            return state.isCancelled
        }
        if isCancelled { stop() }
    }

    /// The send's first bytes are going out (an SNI mirror's write).
    func markRequestBegan() {
        state.withLock { $0.requestBegan = true }
    }

    /// The send started: its body left, or its answer began. A later body never takes an answer begun back.
    func markStarted(_ start: Start) {
        state.withLock { state in
            state.markedStart = max(start, state.markedStart ?? start)
        }
    }

    func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
        let isCancelled = state.withLock { state in
            state.task = task
            return state.isCancelled
        }
        if isCancelled { task.cancel() }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let requestBegan = metrics.transactionMetrics.contains { $0.requestStartDate != nil }
        state.withLock { state in
            state.hasMetrics = true
            state.requestBegan = state.requestBegan || requestBegan
        }
    }
}

//
//  TunnelEventLog.swift
//  DVPNSDK
//

@testable import DVPNTunnel

/// The events a manager sends from the moment the log is made. `errors()` reads them up to a marker it sends last, so
/// an error sent before it cannot be missed, and none sent after it is counted.
@MainActor
struct TunnelEventLog {
    private let manager: TunnelManager
    private let stream: AsyncStream<TunnelEvent>

    init(_ manager: TunnelManager) {
        self.manager = manager
        stream = manager.events()
    }

    /// The errors sent since the log was made. The marker is a `.restarting` status, which the tunnel service never
    /// reports.
    func errors() async -> [TunnelActivationError] {
        manager.broadcaster.send(.status(.restarting), remember: false)
        var errors: [TunnelActivationError] = []
        for await event in stream {
            switch event {
            case .status(.restarting):
                return errors
            case let .error(error):
                errors.append(error)
            case .status:
                continue
            }
        }
        return errors
    }
}

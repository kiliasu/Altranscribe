import Foundation
import Network

/// Whether the system keeps this app off the local network: the person said no when it asked, or turned it off in
/// Settings. A request to a server there then fails the way any unreachable one does, so it is asked of a connection.
enum LocalNetwork {
    /// Tries the server's address for two seconds: a connection left waiting because the local network is denied says so.
    static func denied(host: String, port: Int) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let answer = Answer()
        return await withCheckedContinuation { continuation in
            answer.continuation = continuation
            connection.stateUpdateHandler = { state in
                switch state {
                case .waiting: answer.give(connection.currentPath?.unsatisfiedReason == .localNetworkDenied, closing: connection)
                case .ready, .failed, .cancelled: answer.give(false, closing: connection)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { answer.give(false, closing: connection) }
        }
    }

    /// The probe's one answer, whichever comes first.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<Bool, Never>?

        func give(_ value: Bool, closing connection: NWConnection) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            guard let waiting else { return }
            connection.cancel()
            waiting.resume(returning: value)
        }
    }
}

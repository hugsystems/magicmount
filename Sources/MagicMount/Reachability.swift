import Foundation
import Network

enum Reachability {
    enum Answer: Sendable {
        case reachable
        /// The name doesn't resolve, for example a server only known on another network.
        case unknownHost
        case unreachable
    }

    /// Opens a TCP connection to the server, by default the SMB port. Answers within
    /// `timeout`, so a server on another network doesn't hold up NetFS for a minute.
    /// Blocks, so call it off the main thread.
    static func check(host: String, port: Int = 445, timeout: TimeInterval = 4) -> Answer {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .unreachable }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let done = DispatchSemaphore(value: 0)
        let answer = Locked(Answer.unreachable)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                answer.value = .reachable
                done.signal()
            case .waiting(let error):
                // No route or name yet. The connection retries by itself when the path
                // changes, as with Tailscale coming back, so keep waiting until the timeout.
                if case .dns = error { answer.value = .unknownHost }
            case .failed(let error):
                if case .dns = error { answer.value = .unknownHost }
                done.signal()
            case .cancelled:
                done.signal()
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))
        _ = done.wait(timeout: .now() + timeout)
        connection.stateUpdateHandler = nil
        connection.cancel()
        return answer.value
    }
}

/// Watches servers with connected shares. One missed answer can be a hiccup, for example
/// Tailscale renewing its route or Wi-Fi roaming; three in a row mean the server is gone.
struct LossTracker {
    static let missesUntilLost = 3
    private var misses: [UUID: Int] = [:]

    /// Returns true once, when the server counts as lost.
    mutating func record(answered: Bool, for id: UUID) -> Bool {
        guard !answered else {
            misses[id] = nil
            return false
        }
        let count = (misses[id] ?? 0) + 1
        misses[id] = count
        return count == Self.missesUntilLost
    }

    mutating func forget(_ id: UUID) { misses[id] = nil }
}

/// What a network looks like, to tell a real change from the same network reported again.
/// Tailscale reports its tunnel over and over without anything changing.
enum NetworkKey {
    static func make(satisfied: Bool, interfaces: [String]) -> String {
        satisfied ? Set(interfaces).sorted().joined(separator: ",") : "-"
    }
}

/// How long to wait before trying a server again: 30 seconds, then twice as long
/// each time, at most 15 minutes. A new network or waking up starts over.
enum Backoff {
    static func delay(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(15 * 60, 30 * pow(2, Double(min(failures, 10) - 1)))
    }
}

import Foundation

/// Runs blocking work (sockets, NetFS, smbutil, unmount) on its own threads, so it
/// doesn't hold one of the few threads Swift concurrency shares with the rest of the app.
enum Blocking {
    private static let queue = DispatchQueue(label: "systems.hug.magicmount.blocking", attributes: .concurrent)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// A value shared between threads, behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func modify<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&stored) }
    }
}

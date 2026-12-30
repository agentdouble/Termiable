import Foundation
import os

/// Encodes and writes the state files away from the main thread, one at a time and in the order they were
/// asked for. A snapshot that was not written yet is replaced by the next one of the same file.
///
/// Reading, removing or writing a file synchronously goes through `flush` or `perform`, so the main thread
/// never sees an older version than the one it saved. `flush()` must run before the app quits.
public final class StateFileWriter: @unchecked Sendable {
    public static let shared = StateFileWriter()

    private struct Job {
        let path: String
        /// Distinguishes the entries of a file which is updated rather than replaced.
        let entry: String
        var write: @Sendable () throws -> Void
    }

    private let queue = DispatchQueue(label: "com.agentdouble.termia.state-files", qos: .utility)
    private let lock = NSLock()
    private var pending: [Job] = []
    private var pathInProgress: String?
    private static let log = Logger(subsystem: "com.agentdouble.termia", category: "state-files")

    public init() {}

    public func schedule(_ url: URL, entry: String = "", _ write: @escaping @Sendable () throws -> Void) {
        let path = url.path
        let isNew = lock.withLock {
            if let index = pending.firstIndex(where: { $0.path == path && $0.entry == entry }) {
                pending[index].write = write
                return false
            }
            pending.append(Job(path: path, entry: entry, write: write))
            return true
        }
        if isNew { queue.async { self.runNext() } }
    }

    /// Waits until what was scheduled for this file, or for every file, is on disk.
    public func flush(_ url: URL? = nil) {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let path = url?.path
        let isBusy = lock.withLock {
            path == nil || pathInProgress == path || pending.contains { $0.path == path }
        }
        guard isBusy else { return }
        queue.sync { while runNext(for: path) {} }
    }

    /// Replaces the file right away: snapshots scheduled earlier must not come back over it.
    public func perform<T>(replacing url: URL, _ work: () throws -> T) rethrows -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let path = url.path
        return try queue.sync {
            lock.withLock { pending.removeAll { $0.path == path } }
            return try work()
        }
    }

    @discardableResult
    private func runNext(for path: String? = nil) -> Bool {
        let job: Job? = lock.withLock {
            guard let index = pending.firstIndex(where: { path == nil || $0.path == path }) else { return nil }
            let job = pending.remove(at: index)
            pathInProgress = job.path
            return job
        }
        guard let job else { return false }
        do { try job.write() }
        catch { Self.log.error("State file not saved: \(error.localizedDescription, privacy: .public)") }
        lock.withLock { pathInProgress = nil }
        return true
    }
}

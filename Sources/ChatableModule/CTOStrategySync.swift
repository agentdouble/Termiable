import Foundation
import RemoteSSH

/// Publishes the vault with `work-sync` after a change, in the background. A machine without the command keeps
/// working: the note is already saved locally.
public final class CTOStrategySync: @unchecked Sendable {
    public typealias Runner = @Sendable () throws -> Void

    private let queue = DispatchQueue(label: "Termiable.CTOStrategySync", qos: .utility)
    private let delay: TimeInterval
    private let runner: Runner?
    private let lock = NSLock()
    private var pending: DispatchWorkItem?
    private var failure: String?

    public init(delay: TimeInterval = 3, runner: Runner? = CTOStrategySync.workSync()) {
        self.delay = delay
        self.runner = runner
    }

    public var isAvailable: Bool { runner != nil }
    /// Why the last synchronization failed, until one succeeds.
    public var lastError: String? { lock.withLock { failure } }

    /// Several sections are often written in a row: one synchronization covers them.
    public func schedule() {
        guard let runner else { return }
        let work = DispatchWorkItem { [weak self] in
            let message: String?
            do { try runner(); message = nil } catch { message = error.localizedDescription }
            self?.lock.withLock { self?.failure = message }
        }
        lock.withLock {
            pending?.cancel()
            pending = work
        }
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    public static func workSync(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        retryDelay: TimeInterval = 10
    ) -> Runner? {
        var environment = environment
        // An app opened from the Dock only has the system folders, whose Python is too old for work-sync.
        let folders = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        environment["PATH"] = (folders + [environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        guard let executable = SubprocessRunner.resolveExecutable(named: "work-sync", environment: environment) else { return nil }
        return { [environment] in
            var message = ""
            // Another synchronization may already hold the lock.
            for attempt in 0..<2 {
                if attempt > 0 { Thread.sleep(forTimeInterval: retryDelay) }
                let result = try SubprocessRunner.run(executableURL: executable, arguments: ["sync"], environment: environment,
                                                      currentDirectoryURL: home, timeout: 150)
                if result.terminationStatus == 0 { return }
                let output = [result.stderr, result.stdout].map { String(decoding: $0, as: UTF8.self) }
                    .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
                message = String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))
            }
            throw Failure(errorDescription: message.isEmpty ? "work-sync a échoué." : message)
        }
    }
}

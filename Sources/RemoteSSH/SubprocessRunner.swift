import AppUI
import Darwin
import Foundation

/// Thread-safe cancellation token for an in-flight `SubprocessRunner` invocation.
public final class SubprocessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        let handler: (() -> Void)?
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        handler = onCancel
        onCancel = nil
        lock.unlock()
        handler?()
    }

    fileprivate func register(_ handler: @escaping () -> Void) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return false
        }
        onCancel = handler
        lock.unlock()
        return true
    }

    fileprivate func clear() {
        lock.lock()
        onCancel = nil
        lock.unlock()
    }
}

/// Runs external macOS subprocesses with bounded stdout/stderr, timeout, and SIGTERM -> SIGKILL escalation.
public enum SubprocessRunner {
    public static let defaultTimeout: TimeInterval = 30
    public static let defaultKillGracePeriod: TimeInterval = 1.0
    public static let defaultMaxStdoutBytes: Int = 32 * 1024 * 1024
    public static let defaultMaxStderrBytes: Int = 2 * 1024 * 1024

    public enum OutputOverflowBehavior: Equatable {
        case fail
        case truncate
    }

    public enum Stream: String, Equatable {
        case stdout
        case stderr
    }

    public struct Result: Equatable {
        public let terminationStatus: Int32
        public let terminationReason: Process.TerminationReason
        public let stdout: Data
        public let stderr: Data
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool
    }

    public enum Failure: LocalizedError, Equatable {
        case timedOut(TimeInterval)
        case cancelled
        case outputExceededLimit(stream: Stream, limit: Int)
        case launchFailed(String)

        public var errorDescription: String? {
            switch self {
            case .timedOut:
                return "La commande a dépassé le délai."
            case .cancelled:
                return "La commande a été annulée."
            case let .outputExceededLimit(stream, limit):
                return "La sortie \(stream.rawValue) de la commande dépasse la limite de \(limit) octets."
            case let .launchFailed(message):
                return message
            }
        }
    }

    public static func resolveExecutable(
        named name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let directories = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for directory in directories {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(name)
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            var isDirectory = ObjCBool(false)
            if fileManager.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: resolved.path) {
                return candidate
            }
        }
        return nil
    }

    public static func gitExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL {
        resolveExecutable(named: "git", environment: environment, fileManager: fileManager)
            ?? URL(fileURLWithPath: "/usr/bin/git")
    }

    public static func sanitizedGitEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        allowOptionalLocks: Bool? = nil
    ) -> [String: String] {
        var environment = base
        for key in [
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
            "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            "GIT_PREFIX",
        ] {
            environment.removeValue(forKey: key)
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        if let allowOptionalLocks, !allowOptionalLocks {
            environment["GIT_OPTIONAL_LOCKS"] = "0"
        }
        return environment
    }

    public static func run(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        standardInput: Any = FileHandle.nullDevice,
        timeout: TimeInterval = defaultTimeout,
        killGracePeriod: TimeInterval = defaultKillGracePeriod,
        maxStdoutBytes: Int = defaultMaxStdoutBytes,
        maxStderrBytes: Int = defaultMaxStderrBytes,
        stdoutOverflow: OutputOverflowBehavior = .fail,
        stderrOverflow: OutputOverflowBehavior = .fail,
        cancellation: SubprocessCancellation? = nil
    ) throws -> Result {
        try runInternal(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            currentDirectoryURL: currentDirectoryURL,
            standardInput: standardInput,
            timeout: timeout,
            killGracePeriod: killGracePeriod,
            maxStdoutBytes: maxStdoutBytes,
            maxStderrBytes: maxStderrBytes,
            stdoutOverflow: stdoutOverflow,
            stderrOverflow: stderrOverflow,
            cancellation: cancellation,
            onResourcesCreated: nil
        )
    }

    public static func runInternal(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        standardInput: Any = FileHandle.nullDevice,
        timeout: TimeInterval = defaultTimeout,
        killGracePeriod: TimeInterval = defaultKillGracePeriod,
        maxStdoutBytes: Int = defaultMaxStdoutBytes,
        maxStderrBytes: Int = defaultMaxStderrBytes,
        stdoutOverflow: OutputOverflowBehavior = .fail,
        stderrOverflow: OutputOverflowBehavior = .fail,
        cancellation: SubprocessCancellation? = nil,
        onResourcesCreated: ((_ process: Process, _ controller: AnyObject, _ stdoutPipe: Pipe, _ stderrPipe: Pipe) -> Void)? = nil
    ) throws -> Result {
        if cancellation?.isCancelled == true {
            throw Failure.cancelled
        }
        let effectiveTimeout = max(0, timeout)
        let effectiveGrace = max(0, killGracePeriod)
        let effectiveMaxStdout = max(0, maxStdoutBytes)
        let effectiveMaxStderr = max(0, maxStderrBytes)

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        process.standardInput = standardInput

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let controller = ProcessController(
            process: process,
            timeout: effectiveTimeout,
            killGracePeriod: effectiveGrace
        )
        onResourcesCreated?(process, controller, outPipe, errPipe)

        process.terminationHandler = { [weak controller] _ in
            controller?.markExited()
        }
        defer {
            process.terminationHandler = nil
            cancellation?.clear()
        }

        do {
            try process.run()
        } catch {
            throw Failure.launchFailed(error.localizedDescription)
        }

        if let cancellation {
            let registered = cancellation.register { [weak controller] in
                controller?.requestTermination(reason: .cancelled)
            }
            if !registered {
                controller.requestTermination(reason: .cancelled)
            }
        }

        let outReader = PipeReader(
            handle: outPipe.fileHandleForReading,
            stream: .stdout,
            maxBytes: effectiveMaxStdout,
            overflow: stdoutOverflow,
            onOverflow: { [weak controller] stream, limit in
                controller?.requestTermination(reason: .outputExceeded(stream, limit))
            },
            onStdoutTruncated: { [weak controller] in
                controller?.requestTermination(reason: .stdoutTruncated)
            }
        )
        let errReader = PipeReader(
            handle: errPipe.fileHandleForReading,
            stream: .stderr,
            maxBytes: effectiveMaxStderr,
            overflow: stderrOverflow,
            onOverflow: { [weak controller] stream, limit in
                controller?.requestTermination(reason: .outputExceeded(stream, limit))
            },
            onStdoutTruncated: {}
        )

        outReader.start()
        errReader.start()
        controller.startTimeoutTimer()

        process.waitUntilExit()
        controller.markExited()

        if controller.stopReasonSnapshot() != nil {
            // Stop waiting on any orphan descendant that may have inherited pipe write ends.
            outReader.cancel()
            errReader.cancel()
            outReader.wait()
            errReader.wait()
        } else {
            // Bound pipe drain after normal exit so a background descendant holding
            // inherited stdout/stderr open cannot hang SubprocessRunner indefinitely.
            let drainWindow = max(0.2, min(effectiveTimeout, 1.0))
            let drainDeadline = DispatchTime.now() + drainWindow
            if outReader.wait(timeout: drainDeadline) == .timedOut {
                outReader.cancel()
                outReader.wait()
            }
            if errReader.wait(timeout: drainDeadline) == .timedOut {
                errReader.cancel()
                errReader.wait()
            }
        }

        let outSnapshot = outReader.snapshot()
        let errSnapshot = errReader.snapshot()
        let stopReason = controller.stopReasonSnapshot()

        if let stopReason {
            switch stopReason {
            case .timedOut:
                throw Failure.timedOut(effectiveTimeout)
            case .cancelled:
                throw Failure.cancelled
            case let .outputExceeded(stream, limit):
                throw Failure.outputExceededLimit(stream: stream, limit: limit)
            case .stdoutTruncated:
                break
            }
        }
        if outSnapshot.exceeded {
            throw Failure.outputExceededLimit(stream: .stdout, limit: effectiveMaxStdout)
        }
        if errSnapshot.exceeded {
            throw Failure.outputExceededLimit(stream: .stderr, limit: effectiveMaxStderr)
        }

        return Result(
            terminationStatus: process.terminationStatus,
            terminationReason: process.terminationReason,
            stdout: outSnapshot.data,
            stderr: errSnapshot.data,
            stdoutTruncated: outSnapshot.truncated,
            stderrTruncated: errSnapshot.truncated
        )
    }
}

private enum StopReason {
    case timedOut
    case cancelled
    case outputExceeded(SubprocessRunner.Stream, Int)
    case stdoutTruncated
}

private final class ProcessController: @unchecked Sendable {
    private let process: Process
    private let timeout: TimeInterval
    private let killGracePeriod: TimeInterval
    private let controlQueue = DispatchQueue(label: "mimpli.subprocess.control", qos: .utility)

    private let lock = NSLock()
    private var exited = false
    private var terminationRequested = false
    private var stopReason: StopReason?
    private var timeoutTimer: DispatchSourceTimer?
    private var killTimer: DispatchSourceTimer?

    init(process: Process, timeout: TimeInterval, killGracePeriod: TimeInterval) {
        self.process = process
        self.timeout = timeout
        self.killGracePeriod = killGracePeriod
    }

    func startTimeoutTimer() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in
            self?.requestTermination(reason: .timedOut)
        }

        lock.lock()
        if exited {
            lock.unlock()
            timer.resume()
            timer.cancel()
            return
        }
        timeoutTimer = timer
        lock.unlock()
        timer.resume()
    }

    func requestTermination(reason: StopReason) {
        lock.lock()
        switch reason {
        case .timedOut, .cancelled:
            if exited {
                lock.unlock()
                return
            }
        case .outputExceeded, .stdoutTruncated:
            break
        }
        if stopReason == nil {
            stopReason = reason
        }
        guard !exited, !terminationRequested else {
            lock.unlock()
            return
        }
        terminationRequested = true
        let shouldTerminate = process.isRunning
        let grace = killGracePeriod
        lock.unlock()

        if shouldTerminate {
            process.terminate()
        }

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + grace)
        timer.setEventHandler { [weak self] in
            self?.escalateToKill()
        }

        lock.lock()
        if exited {
            lock.unlock()
            timer.resume()
            timer.cancel()
            return
        }
        killTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func escalateToKill() {
        lock.lock()
        defer { lock.unlock() }
        guard !exited, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    func markExited() {
        lock.lock()
        exited = true
        let t1 = timeoutTimer
        let t2 = killTimer
        timeoutTimer = nil
        killTimer = nil
        lock.unlock()
        t1?.cancel()
        t2?.cancel()
    }

    func stopReasonSnapshot() -> StopReason? {
        lock.lock()
        defer { lock.unlock() }
        return stopReason
    }
}

private final class PipeReader: @unchecked Sendable {
    private enum ReadAction {
        case keepReading
        case stop
    }

    private let handle: FileHandle
    private let fd: Int32
    private let stream: SubprocessRunner.Stream
    private let maxBytes: Int
    private let overflow: SubprocessRunner.OutputOverflowBehavior
    private let onOverflow: (SubprocessRunner.Stream, Int) -> Void
    private let onStdoutTruncated: () -> Void
    private let queue: DispatchQueue

    private let lock = NSLock()
    private let group = DispatchGroup()
    private var readBuffer = [UInt8](repeating: 0, count: 65_536)
    private var data = Data()
    private var truncated = false
    private var exceeded = false
    private var finished = false
    private var source: DispatchSourceRead?

    init(
        handle: FileHandle,
        stream: SubprocessRunner.Stream,
        maxBytes: Int,
        overflow: SubprocessRunner.OutputOverflowBehavior,
        onOverflow: @escaping (SubprocessRunner.Stream, Int) -> Void,
        onStdoutTruncated: @escaping () -> Void
    ) {
        self.handle = handle
        self.fd = handle.fileDescriptor
        self.stream = stream
        self.maxBytes = maxBytes
        self.overflow = overflow
        self.onOverflow = onOverflow
        self.onStdoutTruncated = onStdoutTruncated
        self.queue = DispatchQueue(label: "mimpli.subprocess.pipe.\(stream.rawValue)", qos: .utility)
    }

    func start() {
        group.enter()
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler {
            self.readAvailable()
        }
        readSource.setCancelHandler {
            self.finish()
        }
        lock.lock()
        source = readSource
        lock.unlock()
        readSource.resume()
    }

    func cancel() {
        lock.lock()
        let activeSource = source
        source = nil
        lock.unlock()
        activeSource?.cancel()
    }

    func wait() {
        group.wait()
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        group.wait(timeout: timeout)
    }

    func snapshot() -> (data: Data, truncated: Bool, exceeded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (data, truncated, exceeded)
    }

    private func readAvailable() {
        while true {
            let count = readBuffer.withUnsafeMutableBytes { pointer -> Int in
                guard let baseAddress = pointer.baseAddress else { return 0 }
                return Darwin.read(fd, baseAddress, pointer.count)
            }
            if count > 0 {
                if consume(count: count) == .stop {
                    cancel()
                    return
                }
            } else if count == 0 {
                cancel()
                return
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                cancel()
                return
            }
        }
    }

    private func consume(count: Int) -> ReadAction {
        var triggerOverflow = false
        var triggerStdoutTruncation = false
        var action: ReadAction = .keepReading

        lock.lock()
        if exceeded {
            action = .stop
        } else if truncated {
            action = stream == .stdout ? .stop : .keepReading
        } else {
            let remaining = maxBytes - data.count
            if count <= remaining {
                data.append(contentsOf: readBuffer[0..<count])
            } else {
                switch overflow {
                case .fail:
                    exceeded = true
                    triggerOverflow = true
                    action = .stop
                case .truncate:
                    if remaining > 0 {
                        data.append(contentsOf: readBuffer[0..<remaining])
                    }
                    truncated = true
                    if stream == .stdout {
                        triggerStdoutTruncation = true
                        action = .stop
                    } else {
                        action = .keepReading
                    }
                }
            }
        }
        lock.unlock()

        if triggerOverflow {
            onOverflow(stream, maxBytes)
        } else if triggerStdoutTruncation {
            onStdoutTruncated()
        }
        return action
    }

    private func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        source = nil
        lock.unlock()

        try? handle.close()
        group.leave()
    }
}

import Darwin
import Foundation

public enum ShellQuote {
    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func command(_ arguments: [String]) -> String {
        arguments.map(quote).joined(separator: " ")
    }
}

/// Safe non-blocking pipe reader backed by `DispatchSourceRead` that closes its
/// owned FD exclusively inside the cancel handler, preventing `FileHandle.availableData`
/// crashes and infinite hangs when background descendants inherit stdout/stderr.
public final class StreamingPipeReader: @unchecked Sendable {
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var finished = false
    private let fd: Int32

    public init(
        pipe: Pipe,
        label: String,
        onChunk: @escaping (Data) -> Void
    ) {
        let rawFD = pipe.fileHandleForReading.fileDescriptor
        let ownedFD = dup(rawFD)
        try? pipe.fileHandleForReading.close()
        self.fd = ownedFD
        self.queue = DispatchQueue(label: label, qos: .utility)

        guard ownedFD >= 0 else {
            self.finished = true
            return
        }
        _ = fcntl(ownedFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(ownedFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(ownedFD, F_SETFL, flags | O_NONBLOCK)
        }

        let readSource = DispatchSource.makeReadSource(fileDescriptor: ownedFD, queue: queue)
        self.source = readSource
        group.enter()
        readSource.setEventHandler { [weak self] in
            self?.drain(onChunk: onChunk)
        }
        readSource.setCancelHandler { [weak self] in
            close(ownedFD)
            self?.markDone()
        }
        readSource.activate()
    }

    private func drain(onChunk: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                onChunk(Data(buffer[..<count]))
            } else if count == 0 {
                source?.cancel()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                source?.cancel()
                return
            }
        }
    }

    private func markDone() {
        lock.lock()
        let shouldLeave = !finished
        finished = true
        lock.unlock()
        if shouldLeave {
            group.leave()
        }
    }

    public func finish(timeout: TimeInterval = 0.5) {
        guard fd >= 0 else { return }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            source?.cancel()
            _ = group.wait(timeout: .now() + 0.5)
        }
    }
}

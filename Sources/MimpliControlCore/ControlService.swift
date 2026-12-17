import Foundation
import Darwin

/// Private Unix socket; all app operations are serialized on the main actor.
public final class ControlService {
    public let access: ControlAccess
    private let directory: URL
    private let listener: Int32
    private let maxConcurrentConnections: Int
    private let acceptQueue = DispatchQueue(label: "mimpli.control.accept", qos: .utility)
    private var acceptSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "mimpli.control.io", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var running = true
    private var activeConnections = 0
    private let perform: @MainActor (String, [String: Any]) async throws -> [String: Any]

    public init(
        maxConcurrentConnections: Int = 32,
        perform: @escaping @MainActor (String, [String: Any]) async throws -> [String: Any]
    ) throws {
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.perform = perform
        directory = URL(fileURLWithPath: "/tmp/mimpli-\(getuid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        access = ControlAccess(socket: directory.appendingPathComponent("control.sock").path)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO) }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address: sockaddr_un
        do {
            address = try ControlSocket.address(access.socket)
        } catch {
            close(listener)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(access.socket, 0o600) == 0, listen(listener, 16) == 0 else {
            close(listener); try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO)
        }
        let flags = fcntl(listener, F_GETFL)
        if flags >= 0 { _ = fcntl(listener, F_SETFL, flags | O_NONBLOCK) }
        let listenerFD = listener
        let source = DispatchSource.makeReadSource(fileDescriptor: listenerFD, queue: acceptQueue)
        self.acceptSource = source
        source.setEventHandler { [weak self] in
            self?.drainPendingConnections()
        }
        source.setCancelHandler {
            shutdown(listenerFD, SHUT_RDWR)
            close(listenerFD)
        }
        source.activate()
    }

    private enum AcceptDisposition {
        case accepted
        case rejected
        case stopped
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func acquireConnectionSlot() -> AcceptDisposition {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return .stopped }
        guard activeConnections < maxConcurrentConnections else { return .rejected }
        activeConnections += 1
        return .accepted
    }

    private func releaseConnectionSlot() {
        lock.lock()
        if activeConnections > 0 { activeConnections -= 1 }
        lock.unlock()
    }

    private func rejectConnection(_ fd: Int32) {
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        try? ControlSocket.write(["error": "Too many concurrent Mimpli control connections."], to: fd)
    }

    private func finishConnection(_ fd: Int32, payload: [String: Any]) {
        ioQueue.async { [self] in
            defer {
                close(fd)
                releaseConnectionSlot()
            }
            try? ControlSocket.write(payload, to: fd)
        }
    }

    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        let source = acceptSource
        acceptSource = nil
        lock.unlock()
        source?.cancel()
        try? FileManager.default.removeItem(at: directory)
    }

    private func drainPendingConnections() {
        while isRunning {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            // macOS/BSD accept() inherits O_NONBLOCK from the listener; restore blocking I/O for client reads/writes.
            let clientFlags = fcntl(fd, F_GETFL)
            if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
                _ = fcntl(fd, F_SETFL, clientFlags & ~O_NONBLOCK)
            }
            switch acquireConnectionSlot() {
            case .stopped:
                close(fd)
                return
            case .rejected:
                rejectConnection(fd)
                continue
            case .accepted:
                break
            }
            ControlSocket.protect(fd)
            ioQueue.async { [self] in
                do {
                    let request = try ControlSocket.read(fd)
                    guard isRunning, request["token"] as? String == access.token else { throw ControlFailure("This Mimpli control access has expired.") }
                    guard let tool = request["tool"] as? String, let args = request["arguments"] as? [String: Any] else { throw ControlFailure("Invalid control command.") }
                    try ControlTools.validate(tool, arguments: args)
                    Task { @MainActor [self] in
                        let payload: [String: Any]
                        do {
                            guard self.isRunning else { throw ControlFailure("Mimpli is closing.") }
                            let result = try await self.perform(tool, args)
                            payload = ["result": result]
                        } catch {
                            payload = ["error": error.localizedDescription]
                        }
                        self.finishConnection(fd, payload: payload)
                    }
                } catch {
                    defer {
                        close(fd)
                        releaseConnectionSlot()
                    }
                    try? ControlSocket.write(["error": error.localizedDescription], to: fd)
                }
            }
        }
    }
}

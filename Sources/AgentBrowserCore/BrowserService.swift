import Foundation
import Darwin

public final class BrowserService {
    public typealias Handler = @Sendable (String, String, String, [String: Any]) async throws -> [String: Any]?
    public let socketPath: String
    public let controller: BrowserController
    private let directory: URL
    private let listener: Int32
    private let maxConcurrentConnections: Int
    private let acceptQueue = DispatchQueue(label: "com.mimpli.agent-browser.accept", qos: .utility)
    private var acceptSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "com.mimpli.agent-browser.io", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var accesses: [String: BrowserAccess] = [:]
    private var activeConnections = 0
    private var running = true
    private let handler: Handler?

    public convenience init(profile: URL, headless: Bool = false, maxConcurrentConnections: Int = 32, handler: Handler? = nil) throws {
        try self.init(
            profile: profile,
            headless: headless,
            maxConcurrentConnections: maxConcurrentConnections,
            handler: handler,
            socketFactory: { socket(AF_UNIX, SOCK_STREAM, 0) }
        )
    }

    init(
        profile: URL,
        headless: Bool = false,
        maxConcurrentConnections: Int = 32,
        handler: Handler? = nil,
        socketFactory: () -> Int32
    ) throws {
        self.handler = handler
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        let directory = URL(fileURLWithPath: "/tmp/termish-browser-\(getuid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = directory.appendingPathComponent("control.sock").path
        let listener = socketFactory()
        guard listener >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw POSIXError(.EIO)
        }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address: sockaddr_un
        do {
            address = try BrowserSocket.address(socketPath)
        } catch {
            close(listener)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(socketPath, 0o600) == 0, listen(listener, 16) == 0 else {
            close(listener); try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO)
        }
        self.directory = directory
        self.socketPath = socketPath
        self.listener = listener
        self.controller = BrowserController(profile: profile, headless: headless)
        let flags = fcntl(listener, F_GETFL)
        if flags >= 0 { _ = fcntl(listener, F_SETFL, flags | O_NONBLOCK) }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: acceptQueue)
        self.acceptSource = source
        source.setEventHandler { [weak self] in
            self?.drainPendingConnections()
        }
        source.setCancelHandler {
            shutdown(listener, SHUT_RDWR)
            close(listener)
        }
        source.activate()
    }

    public func register(session: String, label: String) -> BrowserAccess {
        lock.lock(); defer { lock.unlock() }
        if let existing = accesses[session] { return existing }
        let access = BrowserAccess(session: session, label: label, socket: socketPath)
        accesses[session] = access
        return access
    }

    public func revoke(session: String) {
        lock.lock(); accesses.removeValue(forKey: session); lock.unlock()
        Task { await controller.revoke(session: session) }
    }

    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false; accesses.removeAll()
        let source = acceptSource
        acceptSource = nil
        lock.unlock()
        source?.cancel()
        try? FileManager.default.removeItem(at: directory)
        Task { await controller.stop() }
    }

    private func authorized(_ request: [String: Any]) -> BrowserAccess? {
        lock.lock(); defer { lock.unlock() }
        guard running, let session = request["session"] as? String,
              let access = accesses[session], request["token"] as? String == access.token else { return nil }
        return access
    }

    private enum SlotAcquisition {
        case acquired
        case capacityExceeded
        case stopped
    }

    var activeConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeConnections
    }

    private func acquireConnectionSlot() -> SlotAcquisition {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return .stopped }
        guard activeConnections < maxConcurrentConnections else { return .capacityExceeded }
        activeConnections += 1
        return .acquired
    }

    private func releaseConnectionSlot() {
        lock.lock()
        if activeConnections > 0 { activeConnections -= 1 }
        lock.unlock()
    }

    private static func rejectConnection(_ fd: Int32) {
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var receiveTimeout = timeval(tv_sec: 0, tv_usec: 5_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout.size(ofValue: receiveTimeout)))
        var sendTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout.size(ofValue: sendTimeout)))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var scratch = [UInt8](repeating: 0, count: 1024)
        _ = Darwin.read(fd, &scratch, scratch.count)
        try? BrowserSocket.writeMessage(BrowserTools.failure(BrowserFailure("Too many concurrent browser connections.")), to: fd)
        close(fd)
    }

    private func finishConnection(_ fd: Int32, response: [String: Any]) {
        ioQueue.async { [weak self] in
            defer {
                close(fd)
                self?.releaseConnectionSlot()
            }
            try? BrowserSocket.writeMessage(response, to: fd)
        }
    }

    private func drainPendingConnections() {
        while true {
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
            case .capacityExceeded:
                Self.rejectConnection(fd)
                continue
            case .acquired:
                break
            }
            BrowserSocket.protect(fd)
            ioQueue.async { [weak self] in
                guard let self else {
                    close(fd)
                    return
                }
                do {
                    let request = try BrowserSocket.readMessage(fd)
                    guard let access = self.authorized(request) else {
                        throw BrowserFailure("This browser session is no longer authorized. Start a new agent session in Mimpli.")
                    }
                    guard let tool = request["tool"] as? String, let args = request["arguments"] as? [String: Any] else {
                        throw BrowserFailure("Invalid browser command.")
                    }
                    Task { [weak self] in
                        guard let self else {
                            close(fd)
                            return
                        }
                        let response: [String: Any]
                        do {
                            if let handler = self.handler, let custom = try await handler(access.session, access.label, tool, args) {
                                response = custom
                            } else {
                                response = try await self.controller.perform(session: access.session, label: access.label, tool: tool, arguments: args)
                            }
                        } catch {
                            response = BrowserTools.failure(error)
                        }
                        self.finishConnection(fd, response: response)
                    }
                } catch {
                    defer {
                        close(fd)
                        self.releaseConnectionSlot()
                    }
                    try? BrowserSocket.writeMessage(BrowserTools.failure(error), to: fd)
                }
            }
        }
    }
}

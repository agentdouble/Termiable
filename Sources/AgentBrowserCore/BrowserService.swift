import Foundation
import Darwin

public final class BrowserService {
    public typealias Handler = @Sendable (String, String, String, [String: Any]) async throws -> [String: Any]?
    public let socketPath: String
    public let controller: BrowserController
    private let directory: URL
    private let listener: Int32
    private let lock = NSLock()
    private var accesses: [String: BrowserAccess] = [:]
    private var running = true
    private let handler: Handler?

    public init(profile: URL, headless: Bool = false, handler: Handler? = nil) throws {
        self.handler = handler
        directory = URL(fileURLWithPath: "/tmp/termish-browser-\(getuid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        socketPath = directory.appendingPathComponent("control.sock").path
        controller = BrowserController(profile: profile, headless: headless)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = try BrowserSocket.address(socketPath)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(socketPath, 0o600) == 0, listen(listener, 16) == 0 else {
            close(listener); try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO)
        }
        DispatchQueue.global(qos: .utility).async { [self] in acceptConnections() }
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
        lock.unlock()
        shutdown(listener, SHUT_RDWR); close(listener)
        try? FileManager.default.removeItem(at: directory)
        Task { await controller.stop() }
    }

    private func authorized(_ request: [String: Any]) -> BrowserAccess? {
        lock.lock(); defer { lock.unlock() }
        guard running, let session = request["session"] as? String,
              let access = accesses[session], request["token"] as? String == access.token else { return nil }
        return access
    }

    private func acceptConnections() {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            BrowserSocket.protect(fd)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { close(fd); return }
                do {
                    let request = try BrowserSocket.readMessage(fd)
                    guard let access = authorized(request) else { throw BrowserFailure("This browser session is no longer authorized. Start a new agent session in Mimpli.") }
                    guard let tool = request["tool"] as? String, let args = request["arguments"] as? [String: Any] else {
                        throw BrowserFailure("Invalid browser command.")
                    }
                    Task {
                        defer { close(fd) }
                        do {
                            let response: [String: Any]
                            if let handler = self.handler, let custom = try await handler(access.session, access.label, tool, args) {
                                response = custom
                            } else {
                                response = try await self.controller.perform(session: access.session, label: access.label, tool: tool, arguments: args)
                            }
                            try BrowserSocket.writeMessage(response, to: fd)
                        } catch { try? BrowserSocket.writeMessage(BrowserTools.failure(error), to: fd) }
                    }
                } catch {
                    try? BrowserSocket.writeMessage(BrowserTools.failure(error), to: fd)
                    close(fd)
                }
            }
        }
    }
}

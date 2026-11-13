import Foundation
import Darwin

/// Private Unix socket; all app operations are serialized on the main actor.
public final class ControlService {
    public let access: ControlAccess
    private let directory: URL
    private let listener: Int32
    private let lock = NSLock()
    private var running = true
    private let perform: @MainActor (String, [String: Any]) async throws -> [String: Any]

    public init(perform: @escaping @MainActor (String, [String: Any]) async throws -> [String: Any]) throws {
        self.perform = perform
        directory = URL(fileURLWithPath: "/tmp/mimpli-\(getuid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        access = ControlAccess(socket: directory.appendingPathComponent("control.sock").path)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO) }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = try ControlSocket.address(access.socket)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(access.socket, 0o600) == 0, listen(listener, 16) == 0 else {
            close(listener); try? FileManager.default.removeItem(at: directory); throw POSIXError(.EIO)
        }
        DispatchQueue.global(qos: .utility).async { [self] in acceptConnections() }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false; lock.unlock()
        shutdown(listener, SHUT_RDWR); close(listener)
        try? FileManager.default.removeItem(at: directory)
    }
    private func acceptConnections() {
        while isRunning {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            ControlSocket.protect(fd)
            DispatchQueue.global(qos: .utility).async { [self] in
                do {
                    let request = try ControlSocket.read(fd)
                    guard isRunning, request["token"] as? String == access.token else { throw ControlFailure("This Mimpli control access has expired.") }
                    guard let tool = request["tool"] as? String, let args = request["arguments"] as? [String: Any] else { throw ControlFailure("Invalid control command.") }
                    try ControlTools.validate(tool, arguments: args)
                    Task { @MainActor [self] in
                        defer { close(fd) }
                        do {
                            guard self.isRunning else { throw ControlFailure("Mimpli is closing.") }
                            let result = try await self.perform(tool, args)
                            try ControlSocket.write(["result": result], to: fd)
                        } catch { try? ControlSocket.write(["error": error.localizedDescription], to: fd) }
                    }
                } catch {
                    try? ControlSocket.write(["error": error.localizedDescription], to: fd)
                    close(fd)
                }
            }
        }
    }
}

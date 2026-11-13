import Foundation
import Darwin

enum ControlSocket {
    static let maximumMessage = 2_000_000
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ControlFailure("Control socket path is too long.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }
    static func protect(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    }
    static func read(_ fd: Int32) throws -> [String: Any] {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < maximumMessage {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw ControlFailure("Mimpli control connection closed or timed out.") }
            data.append(contentsOf: buffer.prefix(count))
            if let end = data.firstIndex(of: 10) { return try ControlJSON.object(Data(data[..<end])) }
        }
        throw ControlFailure("Control message is too large.")
    }
    static func write(_ value: [String: Any], to fd: Int32) throws {
        var data = try ControlJSON.encode(value); data.append(10)
        guard data.count <= maximumMessage else { throw ControlFailure("Control message is too large.") }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ControlFailure("Mimpli control connection closed.") }
                offset += count
            }
        }
    }
}

public enum ControlClient {
    public static func call(configuration: String, tool: String, arguments: [String: Any]) throws -> [String: Any] {
        try call(access: ControlAccess.read(configuration), tool: tool, arguments: arguments)
    }
    public static func call(access: ControlAccess, tool: String, arguments: [String: Any]) throws -> [String: Any] {
        try ControlTools.validate(tool, arguments: arguments)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        ControlSocket.protect(fd)
        var address = try ControlSocket.address(access.socket)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw ControlFailure("Mimpli control is unavailable. Open the selected Mimpli app first.") }
        try ControlSocket.write(["token": access.token, "tool": tool, "arguments": arguments], to: fd)
        let response = try ControlSocket.read(fd)
        if let error = response["error"] as? String { throw ControlFailure(error) }
        guard let result = response["result"] as? [String: Any] else { throw ControlFailure("Invalid control response.") }
        return result
    }
}

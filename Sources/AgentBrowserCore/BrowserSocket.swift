import Foundation
import Darwin

enum BrowserSocket {
    static let maximumMessage = 20_000_000

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw BrowserFailure("Browser socket path is too long.") }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func protect(_ fd: Int32, responseTimeout: Int = 35) {
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: responseTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func readMessage(_ fd: Int32) throws -> [String: Any] {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count < maximumMessage {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                throw BrowserFailure("The browser command timed out. Read this tab before retrying; the action may still be pending.")
            }
            guard count > 0 else { throw BrowserFailure("The browser controller is unavailable. Open Mimpli and enable Agent Browser.") }
            data.append(contentsOf: buffer.prefix(count))
            if let end = data.firstIndex(of: 10) { return try BrowserJSON.object(Data(data[..<end])) }
        }
        throw BrowserFailure("Browser message is too large.")
    }

    static func writeMessage(_ message: [String: Any], to fd: Int32) throws {
        var data = try BrowserJSON.encode(message); data.append(10)
        guard data.count <= maximumMessage else { throw BrowserFailure("Browser message is too large.") }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw BrowserFailure("Browser connection closed.") }
                offset += count
            }
        }
    }
}

public enum BrowserClient {
    public static func call(access: BrowserAccess, tool: String, arguments: [String: Any]) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        BrowserSocket.protect(fd, responseTimeout: ["browser_click", "browser_fill", "browser_login"].contains(tool) ? 90 : 35)
        var address = try BrowserSocket.address(access.socket)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw BrowserFailure("The browser controller is unavailable. Open Mimpli and enable Agent Browser.") }
        try BrowserSocket.writeMessage(["session": access.session, "token": access.token, "tool": tool, "arguments": arguments], to: fd)
        return try BrowserSocket.readMessage(fd)
    }
}

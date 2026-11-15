import Foundation
import Security
import Darwin

public struct PasswordBrokerError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Versioned IPC adapter only. Vault schema, credentials, policies and login
/// implementation belong to the independent Password for Agents repository.
public final class PasswordBroker: @unchecked Sendable {
    private let transport: ([String: Any]) throws -> [String: Any]
    public init() {
        transport = { payload in try PasswordSocket.request(payload) }
    }
    // Injection remains internal to this package's tests; no runtime environment
    // switch or unsigned-server bypass exists in the application.
    init(transport: @escaping ([String: Any]) throws -> [String: Any]) { self.transport = transport }
    public func call(_ operation: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
        let response: [String: Any] = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [transport] in
                do { continuation.resume(returning: try transport(["channel": "mimpli-v1", "operation": operation, "arguments": arguments])) }
                catch { continuation.resume(throwing: error) }
            }
        }
        guard response["ok"] as? Bool == true else {
            throw PasswordBrokerError(response["error"] as? String ?? "Mets à jour Password for Agents pour connecter Mimpli.")
        }
        if ["connect", "state", "ui"].contains(operation), response["disconnected"] as? Bool != true {
            guard response["protocol"] as? Int == 1 else { throw PasswordBrokerError("Version de Password for Agents incompatible.") }
        }
        return response
    }
}

private enum PasswordSocket {
    static let maximum = 131_072
    static func request(_ payload: [String: Any]) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PasswordBrokerError("Connexion locale impossible.") }
        defer { close(fd) }
        var one: Int32 = 1, timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let bytes = Array(root.appendingPathComponent("PasswordForAgents/broker.sock").path.utf8) + [UInt8(0)]
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw PasswordBrokerError("Chemin local trop long.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { throw PasswordBrokerError("Ouvre le compagnon Password for Agents, puis réessaie.") }
        var uid: uid_t = 0, gid: gid_t = 0, pid: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, trustedServer(pid) else { throw PasswordBrokerError("L’identité du coffre local n’a pas pu être vérifiée.") }
        // Authenticate before sending anything, especially a captured credential.
        var data = try JSONSerialization.data(withJSONObject: payload); data.append(10)
        guard data.count <= maximum else { throw PasswordBrokerError("Demande trop volumineuse.") }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw PasswordBrokerError("Connexion au coffre interrompue.") }
                offset += count
            }
        }
        var response = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while response.count < maximum {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maximum - response.count))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw PasswordBrokerError("Le coffre ne répond pas.") }
            response.append(contentsOf: buffer.prefix(count))
            if let end = response.firstIndex(of: 10) {
                guard let value = try JSONSerialization.jsonObject(with: response[..<end]) as? [String: Any] else { throw PasswordBrokerError("Réponse du coffre invalide.") }
                return value
            }
        }
        throw PasswordBrokerError("Réponse du coffre trop volumineuse.")
    }
    private static func trustedServer(_ pid: Int32) -> Bool {
        var code: SecCode?, requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"com.agentdouble.passwordforagents\" and certificate leaf[subject.OU] = \"LJ44JWQ586\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: pid] as CFDictionary, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

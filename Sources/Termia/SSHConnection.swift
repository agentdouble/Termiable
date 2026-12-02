import Foundation

/// Connection metadata only. Keys and agent credentials stay on their own machine.
struct SSHConnection: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var host: String
    var user: String = ""
    var port: Int = 22
    var identityFile: String = ""
    var projectsRoot: String = "~/Projects"

    var destination: String { user.isEmpty ? host : "\(user)@\(host)" }

    func validated() throws -> SSHConnection {
        var result = self
        result.name = try WorkspaceName.validated(name)
        result.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        result.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:")
        let userCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !result.host.isEmpty, !result.host.hasPrefix("-"),
              result.host.unicodeScalars.allSatisfy(hostCharacters.contains),
              !result.user.hasPrefix("-"), result.user.unicodeScalars.allSatisfy(userCharacters.contains),
              (1...65535).contains(port) else {
            throw RemoteFailure("Enter an SSH hostname or alias, a valid user and a port from 1 to 65535.")
        }
        result.identityFile = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.identityFile.isEmpty {
            result.identityFile = (result.identityFile as NSString).expandingTildeInPath
            guard result.identityFile.hasPrefix("/"), !result.identityFile.contains("\0") else {
                throw RemoteFailure("Choose an absolute path for the SSH key.")
            }
        }
        result.projectsRoot = try Self.folderPath(projectsRoot)
        return result
    }

    static func folderPath(_ input: String) throws -> String {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path == "~" || path.hasPrefix("~/") || path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw RemoteFailure("Enter an absolute remote folder path or one starting with ~/.")
        }
        return path
    }

    func arguments(interactive: Bool) -> [String] {
        var result = ["-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
                      "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no",
                      "-o", "StrictHostKeyChecking=yes", "-p", String(port)]
        if !identityFile.isEmpty { result += ["-o", "IdentitiesOnly=yes", "-i", identityFile] }
        if interactive { result += ["-tt", "-e", "none"] }
        else { result += ["-T", "-o", "BatchMode=yes"] }
        return result + [destination]
    }
}

struct RemoteFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ShellQuote {
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func command(_ arguments: [String]) -> String { arguments.map(quote).joined(separator: " ") }
}

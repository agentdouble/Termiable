import AppUI
import Foundation

/// Connection metadata only. Keys and agent credentials stay on their own machine.
public struct SSHConnection: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var user: String
    public var port: Int
    public var identityFile: String
    public var projectsRoot: String

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        user: String = "",
        port: Int = 22,
        identityFile: String = "",
        projectsRoot: String = "~/Projects"
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.projectsRoot = projectsRoot
    }

    public var destination: String { user.isEmpty ? host : "\(user)@\(host)" }

    public func validated() throws -> SSHConnection {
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
            throw RemoteFailure("Indiquez un nom d’hôte ou un alias SSH, un utilisateur valide et un port entre 1 et 65535.")
        }
        result.identityFile = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.identityFile.isEmpty {
            result.identityFile = (result.identityFile as NSString).expandingTildeInPath
            guard result.identityFile.hasPrefix("/"),
                  !result.identityFile.contains("\0"),
                  !result.identityFile.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
                throw RemoteFailure("Indiquez le chemin complet de la clé SSH.")
            }
        }
        result.projectsRoot = try Self.folderPath(projectsRoot)
        return result
    }

    public func validateUniqueness(against existing: [SSHConnection]) throws {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        for other in existing where other.id != id {
            if other.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame {
                throw RemoteFailure("Une machine nommée « \(other.name) » existe déjà.")
            }
            if other.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedHost,
               other.user.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedUser,
               other.port == port {
                throw RemoteFailure("Cette connexion SSH existe déjà sous le nom « \(other.name) ».")
            }
        }
    }

    public static func folderPath(_ input: String) throws -> String {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path == "~" || path.hasPrefix("~/") || path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw RemoteFailure("Saisissez un chemin distant absolu ou un chemin commençant par ~/.")
        }
        return path
    }

    public func arguments(interactive: Bool) -> [String] {
        var result = ["-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=5",
                      "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no",
                      "-o", "StrictHostKeyChecking=yes", "-p", String(port)]
        if !identityFile.isEmpty { result += ["-o", "IdentitiesOnly=yes", "-i", identityFile] }
        if interactive { result += ["-tt", "-e", "none"] }
        else { result += ["-T", "-o", "BatchMode=yes"] }
        return result + [destination]
    }
}

public struct RemoteFailure: LocalizedError, Equatable {
    public let message: String
    public let isCancelled: Bool
    public init(_ message: String, isCancelled: Bool = false) {
        self.message = message
        self.isCancelled = isCancelled
    }
    public var errorDescription: String? { message }
}

import AppUI
import Foundation

/// Configured remote OS family for an SSH machine.
/// `.auto` detects POSIX vs Windows on first contact and caches the result.
public enum RemotePlatform: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case auto
    case posix
    case windows
}

/// Concrete remote OS family resolved from configuration or live probing.
public enum ResolvedRemotePlatform: String, Equatable, Hashable, Sendable {
    case posix
    case windows

    public var remotePlatform: RemotePlatform {
        switch self {
        case .posix: return .posix
        case .windows: return .windows
        }
    }
}

/// Connection metadata only. Keys and agent credentials stay on their own machine.
public struct SSHConnection: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var user: String
    public var port: Int
    public var identityFile: String
    public var projectsRoot: String
    public var platform: RemotePlatform

    private enum CodingKeys: String, CodingKey {
        case id, name, host, user, port, identityFile, projectsRoot, platform
    }

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        user: String = "",
        port: Int = 22,
        identityFile: String = "",
        projectsRoot: String = "~/Projects",
        platform: RemotePlatform = .auto
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.projectsRoot = projectsRoot
        self.platform = platform
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        user = try container.decode(String.self, forKey: .user)
        port = try container.decode(Int.self, forKey: .port)
        identityFile = try container.decode(String.self, forKey: .identityFile)
        projectsRoot = try container.decode(String.self, forKey: .projectsRoot)
        platform = try container.decodeIfPresent(RemotePlatform.self, forKey: .platform) ?? .auto
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(host, forKey: .host)
        try container.encode(user, forKey: .user)
        try container.encode(port, forKey: .port)
        try container.encode(identityFile, forKey: .identityFile)
        try container.encode(projectsRoot, forKey: .projectsRoot)
        if platform != .auto {
            try container.encode(platform, forKey: .platform)
        }
    }

    public var destination: String { user.isEmpty ? host : "\(user)@\(host)" }

    /// Stable key for caching detected platform per SSH endpoint.
    public var endpointCacheKey: String {
        "\(destination.lowercased())|\(port)|\(identityFile)"
    }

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
        try RemotePath.validateFolderPath(input)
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

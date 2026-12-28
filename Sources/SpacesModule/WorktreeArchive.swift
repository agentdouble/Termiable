import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation
import Darwin

public struct ArchiveReference: Sendable {
    public let path: String
    public let connectionID: UUID?

    public init(path: String, connectionID: UUID?) {
        self.path = path
        self.connectionID = connectionID
    }
}

public struct WorktreeArchiveInfo: Sendable {
    public let entry: ArchivedWorktree
    public var path: String
    public var bytes: Int64
    public var hasChanges: Bool
    public var canRemove: Bool
    public var issue: String?

    public init(
        entry: ArchivedWorktree,
        path: String,
        bytes: Int64 = 0,
        hasChanges: Bool = false,
        canRemove: Bool = false,
        issue: String? = nil
    ) {
        self.entry = entry
        self.path = path
        self.bytes = bytes
        self.hasChanges = hasChanges
        self.canRemove = canRemove
        self.issue = issue
    }
}

/// The document records an archive before any session is stopped or folder is moved.
/// A deterministic destination lets an interrupted move be recovered on the next refresh.
public struct WorktreeArchive: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func inspect(_ entry: ArchivedWorktree, references: [ArchiveReference],
                 connection: SSHConnection? = nil, move: Bool = true) -> WorktreeArchiveInfo {
        let destination = entry.destination(under: root)
        var info = WorktreeArchiveInfo(entry: entry, path: entry.workspace.rootPath)
        do {
            if entry.connectionID != nil {
                guard let connection else {
                    info.canRemove = true
                    info.issue = "Connexion SSH introuvable : seule l’entrée d’archive locale sera retirée."
                    return info
                }
                return try RemoteWorktreeArchive.inspect(entry, destination: destination.path,
                                                        references: references, connection: connection, move: move)
            }
            try validate(entry, destination: destination)
            let manager = FileManager.default
            let archived = manager.fileExists(atPath: destination.path)
            let originalExists = manager.fileExists(atPath: entry.workspace.rootPath)
            info.path = archived ? destination.path : entry.workspace.rootPath
            guard !archived || !originalExists else {
                throw RemoteFailure("Le dossier d’origine et celui de l’archive existent tous les deux. Ils ont été conservés pour vérification.")
            }
            guard !isReferenced(entry, destination: destination.path, references: references) else {
                throw RemoteFailure("Encore utilisé par un projet ou un terminal ouvert : \(info.path)")
            }
            if !archived && originalExists && move {
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try GitWorktree.git(["worktree", "move", "--", entry.workspace.rootPath, destination.path], in: entry.workspace.rootPath)
                info.path = destination.path
            } else if !archived && originalExists {
                throw RemoteFailure("En attente d’archivage : \(entry.workspace.rootPath)")
            }
            if manager.fileExists(atPath: destination.path) {
                info.path = destination.path
                info.hasChanges = !(try GitWorktree.git(["status", "--porcelain", "--untracked-files=normal"], in: destination.path)).isEmpty
                info.bytes = try allocatedBytes(at: destination)
            }
            info.canRemove = true // Missing folders only need their saved archive entry removed.
        } catch { info.issue = error.localizedDescription }
        return info
    }

    public func remove(_ entry: ArchivedWorktree, references: [ArchiveReference], connection: SSHConnection? = nil) throws {
        let destination = entry.destination(under: root)
        if entry.connectionID != nil {
            guard let connection else {
                // The SSH connection was removed: drop only the local metadata entry without touching remote files.
                return
            }
            try RemoteWorktreeArchive.remove(entry, destination: destination.path, references: references, connection: connection)
            return
        }
        try validate(entry, destination: destination)
        guard !isReferenced(entry, destination: destination.path, references: references) else {
            throw RemoteFailure("Ce worktree est encore utilisé par un projet ou un terminal ouvert.")
        }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: entry.workspace.rootPath) else {
            throw RemoteFailure("Le worktree n’a pas été déplacé dans les archives. Son dossier d’origine a été conservé.")
        }
        if manager.fileExists(atPath: destination.path) {
            // The user has confirmed discarding the archived files. Never delete its Git branch.
            try GitWorktree.git(["worktree", "remove", "--force", "--", destination.path], in: destination.path)
        }
        _ = rmdir(destination.deletingLastPathComponent().path)
    }

    private func validate(_ entry: ArchivedWorktree, destination: URL) throws {
        let manager = FileManager.default
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        guard destination.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              !URL(fileURLWithPath: entry.workspace.rootPath).standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else {
            throw RemoteFailure("Le dossier de l’archive est en dehors du dossier Archives de l’application.")
        }
        for folder in [URL(fileURLWithPath: entry.workspace.rootPath), destination] where manager.fileExists(atPath: folder.path) {
            let values = try folder.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw RemoteFailure("Une archive de worktree ne peut pas être un lien symbolique.") }
            let gitFile = folder.appendingPathComponent(".git")
            guard (try gitFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true,
                  (try gitFile.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
                  URL(fileURLWithPath: try GitWorktree.git(["rev-parse", "--show-toplevel"], in: folder.path)).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path,
                  try GitWorktree.git(["branch", "--show-current"], in: folder.path) == entry.workspace.branch else {
                throw RemoteFailure("Le dossier archivé ne correspond plus à ce worktree Git. Il a été conservé.")
            }
        }
    }

    private func isReferenced(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference]) -> Bool {
        references.contains { reference in
            guard reference.connectionID == entry.connectionID else { return false }
            let path = URL(fileURLWithPath: reference.path).standardizedFileURL.resolvingSymlinksInPath().path
            return [entry.workspace.rootPath, destination].contains { root in
                let root = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
                return path == root || path.hasPrefix(root + "/")
            }
        }
    }

    private func allocatedBytes(at folder: URL) throws -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey]
        var failure: Error?
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
            errorHandler: { _, error in failure = error; return false }) else {
            throw RemoteFailure("La taille de l’archive n’a pas pu être lue.")
        }
        var bytes: Int64 = 0
        for case let file as URL in files {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true || values.isSymbolicLink == true {
                bytes += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            }
        }
        if let failure { throw failure }
        return bytes
    }
}

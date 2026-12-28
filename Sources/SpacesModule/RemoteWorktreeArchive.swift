import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

public enum RemoteWorktreeArchive {
    public static func inspect(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference],
                        connection: SSHConnection, move: Bool) throws -> WorktreeArchiveInfo {
        let data = try run(entry, destination: destination, references: references, connection: connection, action: move ? "archive" : "inspect")
        struct Snapshot: Decodable { let path: String; let bytes: Int64; let dirty: Bool; let removable: Bool }
        let result = try JSONDecoder().decode(Snapshot.self, from: data)
        return WorktreeArchiveInfo(entry: entry, path: result.path, bytes: result.bytes,
                                  hasChanges: result.dirty, canRemove: result.removable)
    }

    public static func remove(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference], connection: SSHConnection) throws {
        _ = try run(entry, destination: destination, references: references, connection: connection, action: "remove")
    }

    private static func run(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference],
                            connection: SSHConnection, action: String) throws -> Data {
        if RemoteExecution.isWindows(connection) {
            throw RemoteFailure(WindowsRemoteShell.unsupportedFeatureMessage(for: "L’archivage automatique des worktrees distants"))
        }
        let paths = references.filter { $0.connectionID == entry.connectionID }.map(\.path)
        let payload: [String: Any] = ["source": entry.workspace.rootPath, "destination": destination,
                                   "branch": entry.workspace.branch, "id": entry.id.uuidString,
                                   "references": paths, "action": action]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", script, json]), timeout: 120)
    }

    // Arguments are data, never shell source. Kept separate for local fixture verification.
    public static var script: String { RemotePythonScripts.source(named: "worktree_archive.py") }
}

import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

/// Persistent metadata, independent of the UI and the machine's archive operations.
public struct ArchivedWorktree: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let workspace: IsolatedWorkspace
    public let connectionID: UUID?
    public let archivedAt: Date

    public init(
        id: UUID,
        name: String,
        workspace: IsolatedWorkspace,
        connectionID: UUID?,
        archivedAt: Date
    ) {
        self.id = id
        self.name = name
        self.workspace = workspace
        self.connectionID = connectionID
        self.archivedAt = archivedAt
    }

    public func destination(under localRoot: URL) -> URL {
        let original = URL(fileURLWithPath: workspace.rootPath)
        let root: URL
        if connectionID != nil {
            // Remote copies live in termish/worktrees/<project>/<session>/<repository>.
            root = original.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("archives")
        } else { root = localRoot }
        return root.appendingPathComponent(id.uuidString).appendingPathComponent(original.lastPathComponent)
    }
}

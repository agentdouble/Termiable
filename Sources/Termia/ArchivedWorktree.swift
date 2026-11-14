import Foundation

/// Persistent metadata, independent of the UI and the machine's archive operations.
struct ArchivedWorktree: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let workspace: IsolatedWorkspace
    let connectionID: UUID?
    let archivedAt: Date

    func destination(under localRoot: URL) -> URL {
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

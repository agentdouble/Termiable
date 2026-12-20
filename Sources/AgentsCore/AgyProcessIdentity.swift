import Foundation

/// Identifies a running Antigravity CLI (`agy`) conversation from its foreground open files
/// (`presence/<uuid>.lock` and `conversations/<uuid>.db`), without guessing from history.
public enum AgyProcessIdentity {
    public static func conversation(in paths: [String]) -> UUID? {
        var presenceIDs = Set<UUID>()
        var databaseIDs = Set<UUID>()
        for path in paths {
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent().lastPathComponent
            let name = url.lastPathComponent
            if parent == "presence", name.hasSuffix(".lock"),
               let id = UUID(uuidString: String(name.dropLast(5))) {
                presenceIDs.insert(id)
                continue
            }
            if parent == "conversations" {
                for suffix in [".db", ".db-wal", ".db-shm"] where name.hasSuffix(suffix) {
                    if let id = UUID(uuidString: String(name.dropLast(suffix.count))) {
                        databaseIDs.insert(id)
                    }
                    break
                }
            }
        }
        if !presenceIDs.isEmpty { return presenceIDs.count == 1 ? presenceIDs.first : nil }
        return databaseIDs.count == 1 ? databaseIDs.first : nil
    }
}

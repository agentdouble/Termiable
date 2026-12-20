import Foundation

/// A title may be absent or replaced. The active job's open rollout (or thread writer lock)
/// identifies its conversation without guessing from a folder, title or latest activity.
public enum CodexProcessIdentity {
    private static let rolloutFilename = try! NSRegularExpression(pattern:
        "^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-[0-9a-fA-F-]{36}\\.jsonl$")

    public static func thread(in paths: [String]) -> UUID? {
        var rollouts = Set<UUID>()
        var locks = Set<UUID>()
        for path in paths {
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            if rolloutFilename.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil,
               let id = UUID(uuidString: String(name.dropLast(6).suffix(36))) {
                rollouts.insert(id)
                continue
            }
            if url.deletingLastPathComponent().lastPathComponent == "thread-writer-locks",
               name.hasSuffix(".lock"),
               let id = UUID(uuidString: String(name.dropLast(5))) {
                locks.insert(id)
            }
        }
        if !rollouts.isEmpty { return rollouts.count == 1 ? rollouts.first : nil }
        return locks.count == 1 ? locks.first : nil
    }
}

import Foundation

/// A title may be absent or replaced. The active job's open rollout identifies
/// its conversation without guessing from a folder, title or latest activity.
enum CodexProcessIdentity {
    private static let filename = try! NSRegularExpression(pattern:
        "^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-[0-9a-fA-F-]{36}\\.jsonl$")

    static func thread(in paths: [String]) -> UUID? {
        let ids = Set(paths.compactMap { path -> UUID? in
            let name = URL(fileURLWithPath: path).lastPathComponent
            guard filename.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { return nil }
            return UUID(uuidString: String(name.dropLast(6).suffix(36)))
        })
        return ids.count == 1 ? ids.first : nil
    }
}

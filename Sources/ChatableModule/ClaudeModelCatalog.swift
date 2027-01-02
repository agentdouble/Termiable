import Foundation

/// What Claude Code can be asked for: its aliases, which follow the latest model of each family, then every exact model.
/// The CLI has no command listing them, but caches the account's catalog in `~/.claude/cache/model-catalog/`.
public enum ClaudeModelCatalog {
    public static let directory = ".claude/cache/model-catalog"

    public static let aliases: [ChatableModelOption] = [
        .init(id: "opus", label: "Opus"),
        .init(id: "sonnet", label: "Sonnet"),
        .init(id: "haiku", label: "Haiku"),
        .init(id: "fable", label: "Fable"),
    ]

    /// Stands in until Claude Code has cached a catalog on the machine.
    public static let builtIn: [ChatableModelOption] = {
        let all = ["low", "medium", "high", "xhigh", "max"]
        let withoutXHigh = ["low", "medium", "high", "max"]
        return [
            .init(id: "claude-opus-5-6", label: "Opus 5.6", efforts: all),
            .init(id: "claude-fable-5-2", label: "Fable 5.2", efforts: all),
            .init(id: "claude-sonnet-5-6", label: "Sonnet 5.6", efforts: all),
            .init(id: "claude-haiku-5-5", label: "Haiku 5.5", efforts: all),
            .init(id: "claude-opus-5-5", label: "Opus 5.5", efforts: all),
            .init(id: "claude-sonnet-5-5", label: "Sonnet 5.5", efforts: all),
            .init(id: "claude-opus-4-6", label: "Opus 4.6", efforts: withoutXHigh),
            .init(id: "claude-sonnet-4-6", label: "Sonnet 4.6", efforts: withoutXHigh),
            .init(id: "claude-haiku-4-5-20251001", label: "Haiku 4.5", efforts: []),
        ]
    }()

    /// The aliases, then the account's models; a configured one that neither names comes first.
    public static func models(configured: String?, catalog: Data?) -> [ChatableModelOption] {
        let exact = parse(catalog)
        var models = aliases + (exact.isEmpty ? builtIn : exact)
        if let configured, !models.contains(where: { $0.id.caseInsensitiveCompare(configured) == .orderedSame }) {
            models.insert(ChatableModelOption(id: configured, label: configured), at: 0)
        }
        return models
    }

    /// Models of a cached catalog, in the order of Claude's own picker.
    public static func parse(_ data: Data?) -> [ChatableModelOption] {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let config = (json["catalog"] as? [String: Any])?["config"] as? [String: Any],
              let entries = config["models"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty, seen.insert(id.lowercased()).inserted else { return nil }
            // Retired models are greyed out in Claude's picker, yet the CLI still runs them.
            let retired = entry["section"] as? String == "deprecated"
            if entry["disabled"] as? Bool == true, !retired { return nil }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let efforts = (entry["thinking"] as? [String: Any]).map { thinking in
                thinking["type"] as? String == "effort"
                    ? (thinking["effort_options"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                    : []
            }
            return ChatableModelOption(id: id, label: retired ? "\(name) (obsolète)" : name, efforts: efforts)
        }
    }

    /// The most recently written Claude Code catalog: there is one per account used on the machine.
    static func read(home: URL) -> Data? {
        let folder = home.appendingPathComponent(directory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let newest = files
            .filter { $0.lastPathComponent.hasSuffix("-cc.json") }
            .max {
                let dates = [$0, $1].map { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
                return dates[0] < dates[1]
            }
        return newest.flatMap { try? Data(contentsOf: $0) }
    }
}

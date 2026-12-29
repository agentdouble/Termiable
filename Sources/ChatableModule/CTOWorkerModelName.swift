import AgentsCore
import Foundation

/// Readable form of the model identifiers used by the three CLIs: `claude-opus-5-6` → « Opus 5.6 ».
struct CTOWorkerModelName: Equatable {
    let name: String
    /// Effort carried by the identifier itself, as AGY does (`gemini-4-neon-high`).
    let effort: String?

    init(_ raw: String, agent: SessionAgent) {
        // `[1m]` and the release date say nothing about which model it is.
        var id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\[[^\]]*\]$|-20\d{6}$"#, with: "", options: .regularExpression)
        var parsedEffort: String?
        if agent == .opencode, let hash = id.firstIndex(of: "#") {
            let variant = String(id[id.index(after: hash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            id = String(id[..<hash]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !variant.isEmpty { parsedEffort = variant }
        }
        if (agent == .opencode || agent == .pi), let slash = id.firstIndex(of: "/") {
            let afterSlash = String(id[id.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !afterSlash.isEmpty { id = afterSlash }
        }
        let implied = ChatableAgentConfigResolver.inferredEffort(fromAgyModelLabel: id)
        if agent == .agy {
            parsedEffort = implied
            if let implied {
                id = id.replacingOccurrences(of: "\\s*\\(\(implied)\\)|-\(implied)$", with: "", options: [.regularExpression, .caseInsensitive])
            }
        }
        effort = parsedEffort
        // Already a display name.
        guard !id.contains(" ") else { name = id; return }

        var words: [String] = []
        for part in id.split(separator: "-").map(String.init) {
            if let last = words.last, part.allSatisfy(\.isNumber), part.count < 3, last.allSatisfy({ $0.isNumber || $0 == "." }) {
                words[words.count - 1] = "\(last).\(part)"
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        switch words.first?.lowercased() {
        case "gpt":
            name = "GPT-" + words.dropFirst().joined(separator: "-")
        case "claude":
            words.removeFirst()
            // `claude-3-5-sonnet`: the version used to come first.
            if words.count > 1, words[0].first?.isNumber == true { words.swapAt(0, 1) }
            // AGY also offers Claude models, and the card does not always name the agent.
            name = ((agent == .claude ? [] : ["Claude"]) + words).joined(separator: " ")
        default:
            name = words.joined(separator: " ")
        }
    }
}

extension CTOWorkerRecord {
    /// The model that really ran when known, otherwise the one asked for, with its effort.
    var modelDisplay: String {
        let model = (usedModel ?? self.model)?.nilIfBlank.map { CTOWorkerModelName($0, agent: agent) }
        let effort = (model?.effort ?? usedEffort ?? self.effort)?.nilIfBlank
        return [model?.name ?? "Modèle par défaut", effort.map(ChatableAgentSelectors.displayEffort)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

extension CTOWorkerRecord {
    var conversation: CTOWorkerModelReader.Conversation { .init(agent: agent, id: conversationID ?? "") }

    /// Something the card could still show better.
    var lacksUsedModel: Bool { usedModel == nil || (usedEffort ?? effort) == nil }

    /// Takes what the session says. While the worker runs, its own output has the last word.
    mutating func record(_ use: AgentModelUse) {
        if status == .running, let usedModel {
            if usedModel == use.model { usedEffort = usedEffort ?? use.effort }
            return
        }
        usedModel = use.model
        usedEffort = use.effort
    }
}

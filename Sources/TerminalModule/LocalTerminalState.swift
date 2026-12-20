import AppUI
import AgentsCore
import Foundation

/// Small restart records only: no output buffers, shell environment or live processes.
public struct LocalTerminalState: Codable, Equatable, Sendable {
    public let tabs: [TerminalTabSnapshot]
    public let selectedTabID: UUID
    public let panes: [LocalTerminalPane]

    public init(tabs: [TerminalTabSnapshot], selectedTabID: UUID, panes: [LocalTerminalPane]) {
        self.tabs = tabs
        self.selectedTabID = selectedTabID
        self.panes = panes
    }

    public var isValid: Bool {
        let ids = tabs.flatMap { $0.layout.paneIDs }
        return !tabs.isEmpty && Set(tabs.map(\.id)).count == tabs.count
            && Set(ids).count == ids.count && Set(ids) == Set(panes.map(\.id))
            && panes.count == ids.count
            && tabs.allSatisfy { $0.layout.paneIDs.contains($0.activePaneID) }
    }
}

public struct LocalTerminalPane: Codable, Equatable, Sendable {
    public let id: UUID
    public let directory: String
    public let codexThreadID: UUID?
    public let agentConversation: SavedAgentConversation?

    public init(id: UUID, directory: String, codexThreadID: UUID? = nil, agentConversation: SavedAgentConversation? = nil) {
        self.id = id
        self.directory = directory
        if let agentConversation {
            self.agentConversation = agentConversation
            self.codexThreadID = agentConversation.agent == .codex ? agentConversation.id : nil
        } else if let codexThreadID {
            self.codexThreadID = codexThreadID
            self.agentConversation = SavedAgentConversation(agent: .codex, id: codexThreadID)
        } else {
            self.codexThreadID = nil
            self.agentConversation = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, directory, codexThreadID, agentConversation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let directory = try container.decode(String.self, forKey: .directory)
        let codexThreadID = try container.decodeIfPresent(UUID.self, forKey: .codexThreadID)
        let agentConversation = try container.decodeIfPresent(SavedAgentConversation.self, forKey: .agentConversation)
        self.init(id: id, directory: directory, codexThreadID: codexThreadID, agentConversation: agentConversation)
    }
}

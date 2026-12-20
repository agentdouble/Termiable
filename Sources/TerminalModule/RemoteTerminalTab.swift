import AppUI
import AgentsCore
import Foundation

public enum TerminalSplitDirection: String, Codable, Sendable {
    case right, down
}

public indirect enum TerminalLayoutSnapshot: Codable, Equatable, Sendable {
    case pane(UUID)
    case split(TerminalSplitDirection, TerminalLayoutSnapshot, TerminalLayoutSnapshot)

    public var firstPane: UUID {
        switch self {
        case .pane(let id): return id
        case .split(_, let first, _): return first.firstPane
        }
    }

    public var paneIDs: [UUID] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, let first, let second): return first.paneIDs + second.paneIDs
        }
    }
}

public struct TerminalTabSnapshot: Codable, Equatable, Sendable {
    public let id: UUID
    public let number: Int
    public let layout: TerminalLayoutSnapshot
    public let activePaneID: UUID
    public var dividerFractions: [Double]?

    public init(
        id: UUID,
        number: Int,
        layout: TerminalLayoutSnapshot,
        activePaneID: UUID,
        dividerFractions: [Double]? = nil
    ) {
        self.id = id
        self.number = number
        self.layout = layout
        self.activePaneID = activePaneID
        self.dividerFractions = dividerFractions
    }
}

public typealias RemoteTerminalTab = TerminalTabSnapshot

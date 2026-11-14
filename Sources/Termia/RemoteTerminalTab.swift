import Foundation

enum TerminalSplitDirection: String, Codable {
    case right, down
}

indirect enum TerminalLayoutSnapshot: Codable, Equatable {
    case pane(UUID)
    case split(TerminalSplitDirection, TerminalLayoutSnapshot, TerminalLayoutSnapshot)

    var firstPane: UUID {
        switch self {
        case .pane(let id): return id
        case .split(_, let first, _): return first.firstPane
        }
    }

    var paneIDs: [UUID] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, let first, let second): return first.paneIDs + second.paneIDs
        }
    }
}

struct TerminalTabSnapshot: Codable, Equatable {
    let id: UUID
    let number: Int
    let layout: TerminalLayoutSnapshot
    let activePaneID: UUID
    var dividerFractions: [Double]? = nil
}

typealias RemoteTerminalTab = TerminalTabSnapshot

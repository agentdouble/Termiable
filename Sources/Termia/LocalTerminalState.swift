import Foundation

/// Small restart records only: no output buffers, shell environment or live processes.
struct LocalTerminalState: Codable, Equatable {
    let tabs: [TerminalTabSnapshot]
    let selectedTabID: UUID
    let panes: [LocalTerminalPane]

    var isValid: Bool {
        let ids = tabs.flatMap { $0.layout.paneIDs }
        return !tabs.isEmpty && Set(tabs.map(\.id)).count == tabs.count
            && Set(ids).count == ids.count && Set(ids) == Set(panes.map(\.id))
            && panes.count == ids.count
            && tabs.allSatisfy { $0.layout.paneIDs.contains($0.activePaneID) }
    }
}

struct LocalTerminalPane: Codable, Equatable {
    let id: UUID
    let directory: String
    let codexThreadID: UUID?
}

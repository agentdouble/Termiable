import Foundation

/// Each tab keeps its split layout and terminals alive while another tab is visible.
final class SessionTerminalTab {
    let id: UUID
    let number: Int
    let layout: TerminalSplitView
    var paneIDs: Set<UUID>

    init(pane: WorkspacePane, number: Int, id: UUID? = nil) {
        self.id = id ?? pane.id
        self.number = number
        paneIDs = [pane.id]
        layout = TerminalSplitView(id: pane.id, terminal: pane.terminal.view)
    }

    var title: String { number == 1 ? "Terminal" : "Terminal \(number)" }
}

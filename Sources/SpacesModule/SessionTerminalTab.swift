import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

/// Each tab keeps its split layout and terminals alive while another tab is visible.
public final class SessionTerminalTab {
    public let id: UUID
    public let number: Int
    public let layout: TerminalSplitView
    public var paneIDs: Set<UUID>

    public init(pane: WorkspacePane, number: Int, id: UUID? = nil) {
        self.id = id ?? pane.id
        self.number = number
        paneIDs = [pane.id]
        layout = TerminalSplitView(id: pane.id, terminal: pane.terminal.view)
    }

    public var title: String { number == 1 ? "Terminal" : "Terminal \(number)" }
}

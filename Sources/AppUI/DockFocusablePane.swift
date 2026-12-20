import AppKit

/// Common contract for any interactive pane view hosted inside `SessionDockView`
/// (`TerminalSplitView`, `ChromiumPageView`, `ChatableView`, `FileExplorerView`, `GitDiffView`).
@MainActor
public protocol DockFocusablePane: AnyObject {
    func focus()
}

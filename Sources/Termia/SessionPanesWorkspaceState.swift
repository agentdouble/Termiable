import AppKit
import ChromiumBrowser
import ChatableModule
import CodeToolsModule
import Foundation

/// Owns the live dockable tool views and debounced persistence work items across sessions,
/// keeping `WorkspaceController` focused on navigation and window layout.
final class SessionPanesWorkspaceState {
    var chromeViews: [UUID: ChromiumPageView] = [:]
    var chromeCheckpoint: DispatchWorkItem?
    var chatableViews: [UUID: ChatableView] = [:]
    var chatableIdleSince: [UUID: Date] = [:]
    var fileExplorers: [UUID: FileExplorerView] = [:]
    var explorerCheckpoint: DispatchWorkItem?
    var gitDiffs: [UUID: GitDiffView] = [:]
    var gitDiffCheckpoint: DispatchWorkItem?
    var dockCheckpoint: DispatchWorkItem?

    func flushAndStopMonitoring() {
        explorerCheckpoint?.cancel()
        explorerCheckpoint = nil
        for explorer in fileExplorers.values {
            explorer.checkpoint()
        }
        gitDiffCheckpoint?.cancel()
        gitDiffCheckpoint = nil
        for gitDiff in gitDiffs.values {
            gitDiff.stopMonitoring()
        }
        chromeCheckpoint?.cancel()
        chromeCheckpoint = nil
        dockCheckpoint?.cancel()
        dockCheckpoint = nil
    }
}

extension WorkspaceController {
    var chromeViews: [UUID: ChromiumPageView] {
        get { dockPanesState.chromeViews }
        set { dockPanesState.chromeViews = newValue }
    }
    var chromeCheckpoint: DispatchWorkItem? {
        get { dockPanesState.chromeCheckpoint }
        set { dockPanesState.chromeCheckpoint = newValue }
    }
    var chatableViews: [UUID: ChatableView] {
        get { dockPanesState.chatableViews }
        set { dockPanesState.chatableViews = newValue }
    }
    var chatableIdleSince: [UUID: Date] {
        get { dockPanesState.chatableIdleSince }
        set { dockPanesState.chatableIdleSince = newValue }
    }
    var fileExplorers: [UUID: FileExplorerView] {
        get { dockPanesState.fileExplorers }
        set { dockPanesState.fileExplorers = newValue }
    }
    var explorerCheckpoint: DispatchWorkItem? {
        get { dockPanesState.explorerCheckpoint }
        set { dockPanesState.explorerCheckpoint = newValue }
    }
    var gitDiffs: [UUID: GitDiffView] {
        get { dockPanesState.gitDiffs }
        set { dockPanesState.gitDiffs = newValue }
    }
    var gitDiffCheckpoint: DispatchWorkItem? {
        get { dockPanesState.gitDiffCheckpoint }
        set { dockPanesState.gitDiffCheckpoint = newValue }
    }
    var dockCheckpoint: DispatchWorkItem? {
        get { dockPanesState.dockCheckpoint }
        set { dockPanesState.dockCheckpoint = newValue }
    }
}

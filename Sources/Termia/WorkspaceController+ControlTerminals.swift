import Foundation
import MimpliControlCore

extension WorkspaceController {
    func controlAddTerminal(_ tool: String, args: [String: Any]) throws -> [String: Any] {
        let run: WorkspaceSession, pane: WorkspacePane
        let previousTab: UUID, previousPane: UUID
        let previousLocal: LocalTerminalState?, previousRemote: [RemoteTerminalTab]?, previousRemoteSelection: UUID?
        if tool == "mimpli_terminal_split" {
            let (session, source) = try controlPane(controlID(args, "pane_id")!)
            run = session
            previousTab = run.selectedTabID; previousPane = run.layout.activeID
            previousLocal = run.record.localTerminalState; previousRemote = run.record.remoteTabs; previousRemoteSelection = run.record.selectedRemoteTabID
            guard let added = run.addPane(beside: source.id, direction: TerminalSplitDirection(rawValue: args["direction"] as! String)!) else { throw ControlFailure("Cannot split this pane.") }
            pane = added
        } else {
            guard let session = runs[controlID(args, "session_id")!] else { throw ControlFailure("Select the session to open it first.") }
            run = session
            previousTab = run.selectedTabID; previousPane = run.layout.activeID
            previousLocal = run.record.localTerminalState; previousRemote = run.record.remoteTabs; previousRemoteSelection = run.record.selectedRemoteTabID
            pane = run.addTerminalTab(); configureLayout(run.layout, in: run)
        }
        if let tab = run.tab(containing: pane.id) { run.selectTab(tab.id) }
        do { try controlSaveLayout(run) } catch {
            run.removePane(pane); run.selectTab(previousTab); run.layout.focus(previousPane)
            run.record.localTerminalState = previousLocal; run.record.remoteTabs = previousRemote; run.record.selectedRemoteTabID = previousRemoteSelection
            throw error
        }
        controlRefresh(selecting: run.record, expanding: run.project)
        launch(pane, in: run)
        return ["session_id": run.record.id.uuidString, "pane_id": pane.id.uuidString,
                "tab_id": run.tab(containing: pane.id)!.id.uuidString, "running": pane.terminal.isRunning]
    }

    @MainActor func controlRemove(_ args: [String: Any]) async throws -> [String: Any] {
        let kind = args["kind"] as! String, id = controlID(args, "id")!
        if kind == "tab", closeGitDiff(id) { return ["removed": id.uuidString, "kind": kind] }
        if kind == "tab", closeFileExplorer(id) { return ["removed": id.uuidString, "kind": kind] }
        if kind == "tab", closeChatableTab(id) { return ["removed": id.uuidString, "kind": kind] }
        if kind == "tab", closeChromeTab(id) { return ["removed": id.uuidString, "kind": kind] }
        if kind == "pane" || kind == "tab" {
            let run: WorkspaceSession, ids: [UUID]
            if kind == "pane" {
                let (session, _) = try controlPane(id); run = session; ids = [id]
                guard run.panes.count > 1 else { throw ControlFailure("Remove the session to close its last pane.") }
            } else {
                guard let session = runs.values.first(where: { $0.terminalTabs.contains { $0.id == id } }),
                      let tab = session.terminalTabs.first(where: { $0.id == id }) else { throw ControlFailure("Unknown open tab ID.") }
                run = session; ids = Array(tab.paneIDs)
                guard run.terminalTabs.count > 1 else { throw ControlFailure("Remove the session to close its last tab.") }
            }
            if let connection = run.connection { try await controlRemoteBackground { try RemoteExecution.terminate(connection, panes: ids) } }
            try controlCheckWritable()
            guard runs[run.record.id] === run, ids.allSatisfy({ run.panes[$0] != nil }) else { throw ControlFailure("The terminal layout changed. Refresh mimpli_state.") }
            if kind == "pane" {
                guard run.panes.count > 1 else { throw ControlFailure("Remove the session to close its last pane.") }
            } else {
                guard run.terminalTabs.count > 1, run.terminalTabs.first(where: { $0.id == id })?.paneIDs == Set(ids) else {
                    throw ControlFailure("The terminal layout changed. Refresh mimpli_state.")
                }
            }
            if kind == "pane", let pane = run.panes[id] { removePane(pane, from: run, remoteStopped: true) }
            else { finishClosingTab(id, in: run) }
            try controlSaveLayout(run)
            return ["removed": id.uuidString, "kind": kind]
        }

        let item = try controlObject(kind, id: id)
        let records: [SessionRecord]
        if let project = item as? WorkspaceProject { records = project.sessions }
        else if let record = item as? SessionRecord { records = [record] }
        else { records = [] }
        for record in records {
            let project = document.projects.first { $0.sessions.contains { $0 === record } }
            let connectionID = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
            if let connectionID {
                guard let connection = document.connections.first(where: { $0.id == connectionID }) else { throw ControlFailure("The remote session's SSH connection is missing.") }
                let panes = runs[record.id].map { Array($0.panes.keys) } ?? record.remoteTabs?.flatMap { $0.layout.paneIDs } ?? [record.id]
                try await controlRemoteBackground {
                    try RemoteExecution.terminate(connection, panes: panes)
                    try RemoteSessionCatalog.remove(connection, id: record.id)
                }
            }
        }
        try controlCheckWritable()
        _ = try controlObject(kind, id: id)
        if let project = item as? WorkspaceProject, project.sessions.map(\.id) != records.map(\.id) {
            throw ControlFailure("The project's sessions changed. Refresh mimpli_state before removing it.")
        }
        let previous = document
        for record in records {
            retainWorktreeArchives([record], project: document.projects.first { $0.sessions.contains { $0 === record } }, in: &document)
        }
        let projectSessions = document.projects.map { ($0, $0.sessions, $0.spaceID) }
        let looseSpaces = document.sessions.map { ($0, $0.spaceID) }
        let removedProjectTarget = (item as? WorkspaceProject).map { document.ctoTarget(for: $0) }
        switch item {
        case let space as WorkspaceSpace:
            document.spaces.removeAll { $0 === space }
            for project in document.projects where project.spaceID == space.id { project.spaceID = nil }
            for session in document.sessions where session.spaceID == space.id { session.spaceID = nil }
        case let project as WorkspaceProject:
            document.projects.removeAll { $0 === project }
            document.cto?.removeProject(project, connectionName: removedProjectTarget?.connectionName)
        case let record as SessionRecord:
            document.sessions.removeAll { $0 === record }
            for project in document.projects { project.sessions.removeAll { $0 === record } }
        default: throw ControlFailure("Cannot remove this item.")
        }
        let selected = sidebar.selection as AnyObject?
        let removesSelection = selected === item || records.contains { $0 === selected }
        if records.contains(where: { $0.id == document.selectedSessionID }) { document.selectedSessionID = nil }
        do { try store.save(document) } catch {
            document = previous
            for (project, sessions, space) in projectSessions { project.sessions = sessions; project.spaceID = space }
            for (session, space) in looseSpaces { session.spaceID = space }
            throw error
        }
        if let project = item as? WorkspaceProject, let removedProjectTarget {
            if let ctoID = document.cto?.conversation.id, let liveCTO = chatableViews[ctoID] {
                liveCTO.removeCTOTargets { $0.id == project.id || $0.isSameFolder(as: removedProjectTarget) }
            }
            saveCTOState()
        }
        for record in records { discardSession(record) }
        controlRefresh(selecting: removesSelection ? nil : selected)
        let archives = await withCheckedContinuation { continuation in
            refreshWorktreeArchives(for: records) { continuation.resume(returning: $0) }
        }
        return ["removed": id.uuidString, "kind": kind, "files_retained": true,
                "archive_issues": archives.compactMap(\.issue)]
    }
}

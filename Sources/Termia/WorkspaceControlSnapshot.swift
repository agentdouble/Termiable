import Foundation

extension WorkspaceController {
    func controlSnapshot() -> [String: Any] {
        func optional(_ id: UUID?) -> Any { id.map { $0.uuidString } ?? NSNull() as Any }
        func session(_ record: SessionRecord, project: WorkspaceProject?) -> [String: Any] {
            let run = runs[record.id]
            return ["id": record.id.uuidString, "name": record.title, "title": record.displayTitle,
                "project_id": optional(project?.id), "space_id": optional(record.spaceID),
                "connection_id": optional(record.connectionID ?? project?.connectionID), "directory": record.workingDirectory(in: project),
                "open": run != nil, "selected_tab_id": optional(run.flatMap { selectedGitDiffID($0) ?? selectedExplorerID($0) ?? selectedChatableTabID($0) } ?? record.selectedChromeTabID ?? run?.selectedTabID),
                "dock_groups": (record.dockLayout?.root.groups ?? []).map { group in
                    ["id": group.id.uuidString, "tabs": group.tabs.map(\.uuidString), "selected_tab_id": group.selected.uuidString,
                     "active": record.dockLayout?.activeGroup == group.id] as [String: Any]
                },
                "chrome_tabs": (record.chromeTabs ?? []).map { tab in
                    ["id": tab.id.uuidString, "title": tab.title, "url": tab.url,
                     "owner_id": tab.ownerID.uuidString, "selected": record.selectedChromeTabID == tab.id] as [String: Any]
                },
                "chatable_tabs": (record.chatableTabs ?? []).map { tab in
                    ["id": tab.id.uuidString, "title": tab.tabTitle, "agent": tab.agent.rawValue,
                     "mode": tab.mode.rawValue, "cto_workers_count": chatableViews[tab.id]?.ctoListWorkers().count ?? 0,
                     "directory": tab.directory, "selected": record.selectedChatableTabID == tab.id] as [String: Any]
                },
                "file_explorer": record.fileExplorer.flatMap { explorer in explorer.isOpen
                    ? ["id": explorer.id.uuidString, "selected": record.fileExplorerSelected == true] as [String: Any] : nil } as Any? ?? NSNull(),
                "git_diff": record.gitDiff.flatMap { diff in diff.isOpen
                    ? ["id": diff.id.uuidString, "selected": record.gitDiffSelected == true] as [String: Any] : nil } as Any? ?? NSNull(),
                "tabs": run?.terminalTabs.map { tab in
                    ["id": tab.id.uuidString, "name": tab.title, "selected": record.gitDiffSelected != true && record.fileExplorerSelected != true && record.selectedChatableTabID == nil && record.selectedChromeTabID == nil && run?.selectedTabID == tab.id,
                     "panes": tab.layout.snapshot.paneIDs.compactMap { id -> [String: Any]? in
                         guard let pane = run?.panes[id] else { return nil }
                         return ["id": id.uuidString, "state": String(describing: pane.state), "running": pane.terminal.isRunning,
                                 "focused": tab.layout.activeID == id, "agent": pane.program?.application as Any? ?? NSNull(),
                                 "directory": run?.connection != nil ? record.workingDirectory(in: project)
                                     : (pane.terminal.workingDirectory ?? pane.savedDirectory ?? record.workingDirectory(in: project))]
                     }] as [String: Any]
                } ?? []]
        }
        let selectionValue: Any
        if let machine = sidebar.selection as? WorkspaceMachine {
            selectionValue = ["kind": "machine", "id": machine.id.uuidString]
        } else if let item = sidebar.selection.flatMap({ WorkspaceDragItem($0) }) {
            selectionValue = ["kind": item.kind.rawValue, "id": item.id.uuidString]
        } else if let activeConnectionID {
            selectionValue = ["kind": "machine", "id": activeConnectionID.uuidString]
        } else {
            selectionValue = NSNull()
        }
        return ["app": AppIdentity.displayName, "channel": Bundle.main.object(forInfoDictionaryKey: "TermishChannel") as? String ?? "development",
            "revision": Bundle.main.object(forInfoDictionaryKey: "TermishCommit") as? String ?? "unbundled",
            "view": controlView,
            "active_connection_id": optional(activeConnectionID),
            "kanban_file": kanbanStore.url.path,
            "kanban_count": kanbanDocument.tickets.count,
            "projects_root": settings.projectsRoot,
            "selection": selectionValue,
            "cto": document.cto.map { cto in
                let liveView = chatableViews[cto.conversation.id]
                let workers = liveView?.ctoListWorkers() ?? []
                return ["tab_id": cto.conversation.id.uuidString, "title": cto.conversation.tabTitle,
                 "agent": cto.conversation.agent.rawValue,
                 "running": liveView?.isRunning ?? false,
                 "cto_workers_count": workers.count,
                 "active_workers_count": workers.filter { $0.lifecycle == .active }.count,
                 "attention_workers_count": workers.filter { $0.lifecycle == .attention }.count,
                 "projects": (cto.conversation.ctoTargets ?? []).map {
                     ["target_id": $0.id.uuidString, "name": $0.label, "path": $0.directory,
                      "connection_id": optional($0.connectionID)] as [String: Any]
                 }] as [String: Any]
            } as Any? ?? NSNull(),
            "spaces": document.spaces.map { ["id": $0.id.uuidString, "name": $0.name, "connection_id": optional($0.connectionID), "expanded": sidebar.outline.isItemExpanded($0)] as [String: Any] },
            "connections": document.connections.map {
                ["id": $0.id.uuidString, "name": $0.name, "projects_root": $0.projectsRoot,
                 "active": $0.id == activeConnectionID,
                 "expanded": $0.id == activeConnectionID] as [String: Any]
            },
            "projects": document.projects.map { project in
                ["id": project.id.uuidString, "name": project.name, "path": project.path, "space_id": optional(project.spaceID),
                 "connection_id": optional(project.connectionID), "expanded": sidebar.outline.isItemExpanded(project),
                 "archived": project.archivedAt != nil,
                 "sessions": project.sessions.map { session($0, project: project) }] as [String: Any]
            }, "sessions": document.sessions.map { session($0, project: nil) }]
    }
}

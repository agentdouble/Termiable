import AppKit

extension WorkspaceController {
    func showPullRequests(forSession sessionID: UUID? = nil) {
        guard activeTab == nil, composer == nil, let parent = view.window, parent.attachedSheet == nil else { return }
        let project: WorkspaceProject?
        if let sessionID {
            guard let record = sidebar.selection as? SessionRecord, record.id == sessionID else { return }
            project = self.project(containing: record)
        } else {
            project = sidebar.selection as? WorkspaceProject
        }
        guard let project else { return }
        let source = GitHubPullRequests.Project(path: project.path, connectionID: project.connectionID,
            connection: document.connections.first { $0.id == project.connectionID })
        let bounds = parent.contentLayoutRect
        let sheet = PullRequestsSheet(project: source, executable: pullRequestExecutable,
                                      size: NSSize(width: min(820, bounds.width), height: min(560, bounds.height - 24)))
        sheet.present(on: parent) { [weak self, weak parent, weak responder = parent.firstResponder] in
            if let sessionID, let self, let run = selectedRun, run.record.id == sessionID {
                focusDock(in: run)
                return
            }
            guard let parent, let responder = responder as? NSView,
                  responder.window === parent, !responder.isHiddenOrHasHiddenAncestor else { return }
            parent.makeFirstResponder(responder)
        }
    }
}

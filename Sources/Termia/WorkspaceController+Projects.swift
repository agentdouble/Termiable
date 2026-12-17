import AppKit
import Darwin

extension WorkspaceController {
    func newSpace(on connection: SSHConnection? = nil) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .newSpace
        composerConnection = connection
        detail.compose(title: connection.map { "\($0.name) · \($0.destination)" } ?? "",
                       prompt: "New space", placeholder: "Space name",
                       fieldLabel: "Space name", button: "Create Space",
                       submit: { [weak self] in self?.createSpace(named: $0) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       connections: document.connections.isEmpty ? nil : document.connections,
                       selectedConnection: connection,
                       onMachine: { [weak self] selected in
                           self?.composerConnection = selected
                           self?.detail.updateHeading(selected.map { "\($0.name) · \($0.destination)" } ?? "")
                       })
    }

    func renameProject(_ project: WorkspaceProject) {
        promptForName(title: "Rename Project", name: project.name) { [weak self] name in
            guard let self else { return }
            let previous = project.displayName
            project.displayName = name
            do { try store.save(document) }
            catch { project.displayName = previous; throw error }
        }
    }

    func renameSpace(_ space: WorkspaceSpace) {
        promptForName(title: "Rename Space", name: space.name) { [weak self] name in
            guard let self else { return }
            let previous = space.name
            space.name = name
            do { try store.save(document) }
            catch { space.name = previous; throw error }
        }
    }

    func toggleSpaceChat(_ space: WorkspaceSpace) {
        guard canSave else { return }
        let previous = space.chatEnabled
        space.chatEnabled = !space.isChatEnabled
        do {
            try store.save(document)
        } catch {
            space.chatEnabled = previous
            showError("Couldn’t update space", error)
            return
        }
        updateSidebar(selecting: sidebar.selection as AnyObject?)
        refreshChatContext()
    }

    func confirmSpaceRemoval(_ space: WorkspaceSpace) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(space.name)” from \(AppIdentity.displayName)?"
        if let machine = document.connection(withID: space.connectionID) {
            alert.informativeText = "Its projects and sessions will stay under \(machine.name)."
        } else {
            alert.informativeText = "Its projects and sessions will stay in the sidebar."
        }
        let remove = alert.addButton(withTitle: "Remove Space")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeSpace(space) }
        }
    }

    func removeSpace(_ space: WorkspaceSpace) {
        guard canSave, document.spaces.contains(where: { $0 === space }) else { return }
        let previousSpaces = document.spaces
        let previousProjectSpaces = document.projects.map { ($0, $0.spaceID) }
        let previousSessionSpaces = document.sessions.map { ($0, $0.spaceID) }
        document.spaces.removeAll { $0 === space }
        for project in document.projects where project.spaceID == space.id { project.spaceID = nil }
        for session in document.sessions where session.spaceID == space.id { session.spaceID = nil }
        do {
            try store.save(document)
        } catch {
            document.spaces = previousSpaces
            for (project, spaceID) in previousProjectSpaces { project.spaceID = spaceID }
            for (session, spaceID) in previousSessionSpaces { session.spaceID = spaceID }
            showError("Couldn’t remove space", error)
            return
        }
        let selected = sidebar.selection as AnyObject?
        let removesSelection = selected === space
        let fallback: AnyObject? = document.activeProjects.first(where: { $0.connectionID == space.connectionID }).map { $0 as AnyObject }
            ?? document.spaces.first(where: { $0.connectionID == space.connectionID })
            ?? space.connectionID.flatMap { sidebar.machineNode(for: $0) }
            ?? document.activeProjects.first.map { $0 as AnyObject }
            ?? document.spaces.first
        updateSidebar(selecting: removesSelection ? fallback : selected)
        refreshAgentOverview()
        render(focus: removesSelection)
    }

    func promptForName(title: String, name: String, save: @escaping (String) throws -> Void) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: name)
        field.font = WorkspaceTheme.ui(13)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try save(WorkspaceName.validated(field.stringValue))
                updateSidebar(selecting: sidebar.selection as AnyObject?)
                refreshAgentOverview()
                render()
            } catch { showError("Couldn’t rename", error) }
        }
        field.selectText(nil)
    }

    func createSpace(named name: String) {
        do {
            let space = try WorkspaceSpace(name: name, connectionID: composerConnection?.id)
            var updated = document
            updated.spaces.append(space)
            try store.save(updated)
            document = updated
            composer = nil
            composerConnection = nil
            updateSidebar(selecting: space)
            render()
        } catch {
            showError("Couldn’t create space", error)
        }
    }

    func addProject(in space: WorkspaceSpace? = nil, on connection: SSHConnection? = nil) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .newProject
        let initialConnection = connection ?? document.connection(withID: space?.connectionID)
        composerConnection = space != nil ? document.connection(withID: space?.connectionID) : initialConnection
        let lockedToSpaceMachine = space != nil
        let initialHeading: String
        if let conn = composerConnection {
            initialHeading = lockedToSpaceMachine ? "\(conn.name) · \(conn.projectsRoot)" : conn.projectsRoot
        } else {
            initialHeading = settings.projectsRoot
        }
        detail.compose(title: initialHeading, prompt: "New project", placeholder: "Project name",
                       fieldLabel: "Project name", button: "Create Project",
                       submit: { [weak self] in self?.createProject(named: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browseTitle: "Existing Folder", browse: { [weak self] in
                           self?.attachProject(in: space, on: self?.composerConnection)
                       },
                       connections: lockedToSpaceMachine ? nil : document.connections,
                       selectedConnection: composerConnection,
                       onMachine: { [weak self] connection in
                           self?.composerConnection = connection
                           self?.detail.updateHeading(connection?.projectsRoot ?? self?.settings.projectsRoot ?? "")
                       })
    }

    func createProject(named name: String, in space: WorkspaceSpace?) {
        if let connection = composerConnection {
            let spaceID = space?.id
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.createFolder(connection, name: name) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, canSave, !isShuttingDown, view.window?.attachedSheet == nil,
                          document.connections.contains(connection) else { return }
                    let validSpace = spaceID.flatMap { self.document.space(withID: $0) }
                    do { try registerProject(URL(fileURLWithPath: result.get()), in: validSpace, connection: connection) }
                    catch { showError("Couldn’t create project", error) }
                }
            }
            return
        }
        do {
            let folder = try ProjectDirectories.create(named: name, under: settings.projectsRoot)
            do { try registerProject(folder, in: space) }
            catch {
                _ = rmdir(folder.path)
                throw error
            }
        } catch {
            showError("Couldn’t create project", error)
        }
    }

    func attachProject(in space: WorkspaceSpace?, on connection: SSHConnection? = nil) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .existingFolder
        let initialConnection = connection ?? document.connection(withID: space?.connectionID)
        composerConnection = space != nil ? document.connection(withID: space?.connectionID) : initialConnection
        let lockedToSpaceMachine = space != nil
        let initialHeading: String
        if let conn = composerConnection {
            initialHeading = lockedToSpaceMachine ? "\(conn.name) · \(conn.projectsRoot)" : conn.projectsRoot
        } else {
            initialHeading = ""
        }
        detail.compose(title: initialHeading, prompt: "Attach a folder",
                       placeholder: composerConnection?.projectsRoot ?? "/Users/you/Projects/my-project",
                       fieldLabel: "Project folder path", button: "Add Project", preferredFieldWidth: 520,
                       submit: { [weak self] in self?.addFolder(at: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browse: { [weak self] in self?.browseForProject(in: space) },
                       connections: lockedToSpaceMachine ? nil : document.connections,
                       selectedConnection: composerConnection,
                       onMachine: { [weak self] connection in
                           self?.composerConnection = connection
                           self?.detail.updateHeading(connection?.projectsRoot ?? "")
                       })
    }

    func browseForProject(in space: WorkspaceSpace?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        if let connection = composerConnection {
            let picker = RemoteFolderPicker(connection: connection)
            remoteFolderPicker = picker
            picker.onChoose = { [weak self] path in
                do { try self?.registerProject(URL(fileURLWithPath: path), in: space, connection: connection) }
                catch { self?.showError("Couldn’t add project", error) }
            }
            picker.onClose = { [weak self] in self?.remoteFolderPicker = nil }
            picker.present(on: window)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Add Project"
        panel.prompt = "Add"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addFolder(at: url.path, in: space)
        }
    }

    func addFolder(at input: String, in space: WorkspaceSpace?) {
        if let connection = composerConnection {
            let spaceID = space?.id
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.folders(connection, at: input).path }
                DispatchQueue.main.async { [weak self] in
                    guard let self, canSave, !isShuttingDown, view.window?.attachedSheet == nil,
                          document.connections.contains(connection) else { return }
                    let validSpace = spaceID.flatMap { self.document.space(withID: $0) }
                    do { try registerProject(URL(fileURLWithPath: result.get()), in: validSpace, connection: connection) }
                    catch { showError("Couldn’t add project", error) }
                }
            }
            return
        }
        do { try registerProject(ProjectDirectories.existing(input.trimmingCharacters(in: .whitespacesAndNewlines)), in: space) }
        catch { showError("Couldn’t add project", error) }
    }

    func createProject(from pane: WorkspacePane, in run: WorkspaceSession) {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil,
              runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        let spaceID = run.project?.spaceID ?? run.record.spaceID
        guard let connection = run.connection else {
            createProject(from: pane.terminal, in: document.space(withID: spaceID))
            return
        }
        let paneID = pane.id
        remoteQueue.async { [weak self] in
            let result = Result { try RemoteExecution.terminalDirectory(connection, paneID: paneID) }
            DispatchQueue.main.async { [weak self] in
                guard let self, canSave, !isShuttingDown, view.window?.attachedSheet == nil,
                      document.connections.contains(connection) else { return }
                do {
                    try registerProject(URL(fileURLWithPath: result.get(), isDirectory: true),
                                        in: document.space(withID: spaceID), connection: connection, moveExisting: false)
                } catch { showError("Couldn’t create project", error) }
            }
        }
    }

    func createProject(from terminal: TerminalPane, in space: WorkspaceSpace? = nil) {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil else { return }
        do {
            guard let path = terminal.workingDirectory else { throw ProjectDirectories.Failure.terminalDirectoryUnavailable }
            try registerProject(ProjectDirectories.existing(path), in: space, moveExisting: false)
        } catch { showError("Couldn’t create project", error) }
    }

    func isLocalSession(_ record: SessionRecord) -> Bool {
        let connectionID = record.connectionID ?? (record.directory == nil ? project(containing: record)?.connectionID : nil)
        return connectionID == nil
    }

    func liveDirectory(for pane: WorkspacePane, in run: WorkspaceSession) -> String? {
        guard run.connection == nil else { return nil }
        return pane.terminal.workingDirectory ?? pane.savedDirectory ?? run.workingDirectory
    }

    func liveDirectory(for record: SessionRecord) -> String? {
        guard isLocalSession(record) else { return nil }
        if let run = runs[record.id] {
            return run.focusedPane.flatMap { liveDirectory(for: $0, in: run) } ?? run.workingDirectory
        }
        if let local = record.localTerminalState, local.isValid {
            let activePaneID = local.tabs.first { $0.id == local.selectedTabID }?.activePaneID ?? local.tabs.first?.activePaneID
            if let activePaneID, let directory = local.panes.first(where: { $0.id == activePaneID })?.directory {
                return directory
            }
        }
        return record.workingDirectory(in: project(containing: record))
    }

    func openInFinder(path: String) {
        guard !isShuttingDown, view.window?.attachedSheet == nil else { return }
        do {
            let folder = try ProjectDirectories.existing(path)
            _ = openFolderInFinder(folder)
        } catch {
            showError("Couldn’t open folder in Finder", error)
        }
    }

    func openInFinder(pane: WorkspacePane, in run: WorkspaceSession) {
        guard let path = liveDirectory(for: pane, in: run) else { return }
        openInFinder(path: path)
    }

    func openInFinder(tabID: UUID, in run: WorkspaceSession) {
        guard run.connection == nil else { return }
        if let chat = run.record.chatableTabs?.first(where: { $0.id == tabID }) {
            openInFinder(path: chat.directory)
            return
        }
        if let tab = run.terminalTabs.first(where: { $0.id == tabID }),
           let pane = run.panes[tab.layout.activeID],
           let path = liveDirectory(for: pane, in: run) {
            openInFinder(path: path)
            return
        }
        openInFinder(session: run.record)
    }

    func openInFinder(session record: SessionRecord) {
        guard let path = liveDirectory(for: record) else { return }
        openInFinder(path: path)
    }

    func openInFinder(project: WorkspaceProject) {
        guard project.connectionID == nil else { return }
        openInFinder(path: project.path)
    }

    @discardableResult
    func registerProject(_ url: URL, in space: WorkspaceSpace?, connection: SSHConnection? = nil,
                         moveExisting: Bool = true) throws -> WorkspaceProject {
        guard !archiveIsMoving(url.path, connectionID: connection?.id) else {
            throw RemoteFailure("Wait for this worktree's archive operation to finish.")
        }
        let path = connection == nil ? url.resolvingSymlinksInPath().standardizedFileURL.path : url.path
        let project: WorkspaceProject
        if let existing = document.projects.first(where: { $0.path == path && $0.connectionID == connection?.id }) {
            project = existing
            let previousArchive = project.archivedAt
            project.archivedAt = nil
            do {
                if moveExisting, let space, project.spaceID != space.id { try assign(project, to: space) }
                else if previousArchive != nil { try store.save(document) }
            } catch {
                project.archivedAt = previousArchive
                throw error
            }
        } else {
            project = WorkspaceProject(path: path, spaceID: space?.id, connectionID: connection?.id)
            var updated = document
            updated.projects.append(project)
            try store.save(updated)
            document = updated
        }
        leaveTab(restoreSelection: false)
        composer = nil
        updateSidebar(selecting: project, expanding: project)
        render()
        if connection != nil { refreshRemoteSessions(project) }
        return project
    }

    func setProjectArchived(_ project: WorkspaceProject, archived: Bool) {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil,
              document.projects.contains(where: { $0 === project }),
              (project.archivedAt != nil) != archived else { return }
        if archived, preparingWorktrees.contains(project.id) {
            showError("Couldn’t archive project", RemoteFailure("Wait for the isolated terminal to finish opening."))
            return
        }
        let previousArchive = project.archivedAt
        let previousSession = document.selectedSessionID
        project.archivedAt = archived ? Date() : nil
        if archived, project.sessions.contains(where: { $0.id == previousSession }) { document.selectedSessionID = nil }
        do { try store.save(document) }
        catch {
            project.archivedAt = previousArchive
            document.selectedSessionID = previousSession
            showError(archived ? "Couldn’t archive project" : "Couldn’t restore project", error)
            return
        }
        if archived {
            let selected = sidebar.selection as AnyObject?
            let selectionIsArchived = selected === project || project.sessions.contains { $0 === selected }
            let fallback = document.space(withID: project.spaceID) as AnyObject?
                ?? document.activeProjects.first(where: { $0.connectionID == project.connectionID })
                ?? project.connectionID.flatMap { sidebar.machineNode(for: $0) }
                ?? document.activeProjects.first
            if selectionIsArchived { composer = nil }
            updateSidebar(selecting: selectionIsArchived ? fallback : selected)
            refreshAgentOverview()
            render()
        } else {
            controlRefresh(selecting: project, expanding: project)
        }
    }

    func performDrop(_ drop: WorkspaceDrop) -> Bool {
        guard canSave, view.window?.attachedSheet == nil, !isShuttingDown else { return false }
        let selected = sidebar.selection as AnyObject?
        do {
            let undo = try WorkspaceMove.apply(drop, to: &document)
            do { try store.save(document) }
            catch { undo.apply(to: &document); throw error }
            if drop.item.kind == .session, let run = runs[drop.item.id] {
                let project = document.projects.first { $0.sessions.contains { $0.id == run.record.id } }
                run.move(to: project)
            }
            let moved = WorkspaceMove.object(drop.item, in: document)
            let selection = selected ?? moved
            let project = (selection as? WorkspaceProject) ?? document.projects.first { project in
                project.sessions.contains { $0 === selection }
            }
            updateSidebar(selecting: selection, expanding: project)
            sidebar.reveal(drop.destination)
            if let activeTab { sidebar.selectTab(activeTab) }
            refreshAgentOverview()
            render(focus: false)
            return true
        } catch {
            showError("Couldn’t move item", error)
            return false
        }
    }

    func assign(_ project: WorkspaceProject, to space: WorkspaceSpace?) throws {
        let previous = project.spaceID
        guard previous != space?.id else { return }
        project.spaceID = space?.id
        do { try store.save(document) }
        catch {
            project.spaceID = previous
            throw error
        }
    }

    func confirmProjectRemoval(_ project: WorkspaceProject) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(project.name)” from \(AppIdentity.displayName)?"
        alert.informativeText = project.sessions.isEmpty
            ? "Its folder and files will stay on disk."
            : "\(AppIdentity.displayName) will close its sessions and archive their isolated worktrees. The project folder and its files will stay on disk."
        let remove = alert.addButton(withTitle: "Remove Project")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeProject(project) }
        }
    }

    func removeProject(_ project: WorkspaceProject, remoteStopped: Bool = false) {
        if !remoteStopped, endRemoteSessions(project.sessions, in: project, then: { [weak self] in
            self?.removeProject(project, remoteStopped: true)
        }) { return }
        guard let index = document.projects.firstIndex(where: { $0 === project }) else { return }
        var updated = document
        updated.projects.remove(at: index)
        retainWorktreeArchives(project.sessions, project: project, in: &updated)
        do {
            try store.save(updated)
        } catch {
            showError("Couldn’t remove project", error)
            return
        }

        let previousSelection = sidebar.selection
        let selectedSession = previousSelection as? SessionRecord
        let removesSelection = (previousSelection as? WorkspaceProject) === project
            || project.sessions.contains { $0 === selectedSession }
        let selection: AnyObject?
        if removesSelection {
            selection = updated.space(withID: project.spaceID).map { $0 as AnyObject }
                ?? updated.activeProjects.first(where: { $0.connectionID == project.connectionID }).map { $0 as AnyObject }
                ?? project.connectionID.flatMap { sidebar.machineNode(for: $0) }
                ?? updated.activeProjects.first.map { $0 as AnyObject }
                ?? updated.spaces.first
        } else {
            selection = previousSelection as AnyObject?
        }

        document = updated
        for record in project.sessions { discardSession(record) }
        refreshWorktreeArchives(for: project.sessions)
        updateSidebar(selecting: selection)
        refreshAgentOverview()
        render(focus: removesSelection)
    }

    func cancelComposer() {
        composer = nil
        render(focus: true)
    }
}

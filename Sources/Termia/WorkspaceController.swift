import AppKit
import Darwin
import TerminalCore

final class WorkspaceController: NSSplitViewController {
    let sidebar = ProjectSidebar()
    let detail: WorkspaceDetail
    let store: WorkspaceStore
    private let codexTitles = CodexConversationStore()
    private let codexTitleQueue = DispatchQueue(label: "Termia.CodexTitles", qos: .utility)
    private let worktreeQueue = DispatchQueue(label: "Mimpli.Worktrees", qos: .userInitiated)
    private var preparingWorktrees: Set<UUID> = []
    let settings: TermiaSettings
    var document = WorkspaceDocument()
    private var sessionIndex = WorkspaceSessionIndex()
    private(set) var runs: [UUID: WorkspaceSession] = [:]
    private(set) var canSave = true
    private(set) var isShuttingDown = false
    private var activeTab: WorkspaceTab?
    private enum Composer { case newProject, existingFolder, newSpace }
    private var composer: Composer?
    private var composerConnection: SSHConnection?
    private var remoteFolderPicker: RemoteFolderPicker?
    private let remoteQueue = DispatchQueue(label: "Mimpli.SSH", qos: .userInitiated)
    private var endingRemotePanes: Set<UUID> = []
    let archiveQueue = DispatchQueue(label: "Mimpli.WorktreeArchives", qos: .utility)
    var archiveOperations = 0

    init(settings: TermiaSettings, store: WorkspaceStore = WorkspaceStore()) {
        self.settings = settings
        self.store = store
        detail = WorkspaceDetail(settings: settings)
        super.init(nibName: nil, bundle: nil)
        // The custom split view needs its items before the controller sets it up.
        let split = SkySplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        splitView = split
        // A plain item: the sidebar paints its own sky instead of the system sidebar material.
        let sidebarItem = NSSplitViewItem(viewController: sidebar)
        sidebarItem.minimumThickness = 220
        sidebarItem.maximumThickness = 380
        sidebarItem.preferredThicknessFraction = 0.27
        sidebarItem.canCollapse = false
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        addSplitViewItem(sidebarItem)
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 400
        addSplitViewItem(detailItem)
        settings.onProjectsRootChanged = { [weak self] in
            guard let self, composer == .newProject else { return }
            detail.updateHeading(self.settings.projectsRoot)
        }
    }

    required init?(coder: NSCoder) { nil }

    var hasActiveSessions: Bool { runs.values.contains { $0.hasActiveShell } }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureWorktreeArchives()

        detail.settingsPanel.connectionsView.read = { [weak self] in self?.document.connections ?? [] }
        detail.settingsPanel.connectionsView.onSave = { [weak self] connection in
            guard let self, canSave else { throw RemoteFailure("The workspace is read-only.") }
            var updated = document
            if let index = updated.connections.firstIndex(where: { $0.id == connection.id }) {
                guard !runs.values.contains(where: { $0.connection?.id == connection.id && $0.hasActiveShell }) else {
                    throw RemoteFailure("Disconnect this machine’s terminals before editing its connection.")
                }
                let previous = updated.connections[index]
                if previous.host != connection.host || previous.user != connection.user || previous.port != connection.port {
                    let referenced = document.projects.contains { $0.connectionID == connection.id }
                        || (document.sessions + document.projects.flatMap(\.sessions)).contains { $0.connectionID == connection.id }
                        || document.archivedWorktrees.contains { $0.connectionID == connection.id }
                    guard !referenced else { throw RemoteFailure("Add another connection to use a different machine for existing projects.") }
                }
                updated.connections[index] = connection
            } else { updated.connections.append(connection) }
            try store.save(updated)
            document = updated
            for run in Array(runs.values) where run.connection?.id == connection.id { discardSession(run.record) }
            updateSidebar(selecting: sidebar.selection as AnyObject?)
        }
        detail.settingsPanel.connectionsView.onRemove = { [weak self] id in
            guard let self, canSave else { throw RemoteFailure("The workspace is read-only.") }
            guard !document.projects.contains(where: { $0.connectionID == id }),
                  !(document.sessions + document.projects.flatMap(\.sessions)).contains(where: { $0.connectionID == id }),
                  !document.archivedWorktrees.contains(where: { $0.connectionID == id }) else {
                throw RemoteFailure("Remove this connection’s projects, sessions and archived worktrees before removing the connection.")
            }
            var updated = document
            updated.connections.removeAll { $0.id == id }
            try store.save(updated); document = updated
        }

        sidebar.onAddProject = { [weak self] space in self?.addProject(in: space) }
        sidebar.onAttachProject = { [weak self] space in self?.attachProject(in: space) }
        sidebar.onNewSpace = { [weak self] in self?.newSpace() }
        sidebar.onNewTerminal = { [weak self] in self?.newTerminal() }
        sidebar.onRemoveProject = { [weak self] project in self?.confirmProjectRemoval(project) }
        sidebar.onRenameProject = { [weak self] project in self?.renameProject(project) }
        sidebar.onRenameSpace = { [weak self] space in self?.renameSpace(space) }
        sidebar.onDrop = { [weak self] drop in self?.performDrop(drop) == true }
        sidebar.onNewSession = { [weak self] project in self?.newSession(in: project) }
        sidebar.onNewIsolatedSession = { [weak self] project in self?.newIsolatedSession(in: project) }
        sidebar.onRefreshRemoteSessions = { [weak self] project in self?.refreshRemoteSessions(project) }
        sidebar.isPreparingWorktree = { [weak self] project in self?.preparingWorktrees.contains(project.id) == true }
        sidebar.onDeleteSession = { [weak self] record in self?.deleteSession(record) }
        sidebar.onSelection = { [weak self] _ in
            guard let self else { return }
            document.selectedSessionID = (sidebar.selection as? SessionRecord)?.id
            if canSave { try? store.save(document) }
            leaveTab(restoreSelection: false)
            composer = nil
            render(focus: true)
        }
        sidebar.onSettings = { [weak self] in self?.showSettings() }
        sidebar.onAgents = { [weak self] in self?.showAgents() }
        detail.agentOverview.onOpenPane = { [weak self] sessionID, paneID in
            self?.openAgentPane(sessionID: sessionID, paneID: paneID)
        }
        detail.terminalTabs.onNewTerminal = { [weak self] in self?.newTerminalTab() }
        detail.terminalTabs.onSelect = { [weak self] id in self?.selectTerminalTab(id) }
        detail.terminalTabs.onClose = { [weak self] id in self?.closeTerminalTab(id) }
        detail.terminalTabs.onBrowser = { [weak self] in
            guard let self, let run = selectedRun, run.connection == nil, let pane = run.focusedPane else { return }
            AgentBrowserCoordinator.shared.show(pane.id, in: view.window)
        }
        sidebar.sessionActionLabel = { [weak self] record in self?.sessionActionLabel(record) }
        sidebar.onSessionAction = { [weak self] record in self?.performSessionAction(record) }
        sidebar.presentation = { [weak self] record in self?.presentation(for: record) }
    }

    func loadProjects() {
        do {
            document = try store.load()
            // Shells are opened afresh; saved agent metadata belongs to exited processes.
            var clearedAgents = false
            for record in document.sessions + document.projects.flatMap(\.sessions) {
                if record.clearAgentMetadata() { clearedAgents = true }
            }
            if clearedAgents { try store.save(document) }
            let records = document.sessions + document.projects.flatMap(\.sessions)
            let initial = records.first { $0.id == document.selectedSessionID }.map { $0 as AnyObject }
                ?? document.projects.first.map { $0 as AnyObject } ?? document.sessions.first
            updateSidebar(selecting: initial)
        } catch {
            canSave = false
            showError("Couldn’t open projects", error)
        }
        render()
    }

    func stopAll() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        document.selectedSessionID = (sidebar.selection as? SessionRecord)?.id ?? document.selectedSessionID
        for run in runs.values {
            if run.connection == nil {
                for pane in run.panes.values where pane.program?.application == "codex" && pane.codexThreadID == nil {
                    if let prefix = pane.codexThreadPrefix { pane.codexThreadID = codexTitles.thread(matching: prefix) }
                }
            }
            _ = run.saveRemoteLayout()
            _ = run.saveLocalState()
        }
        if canSave { try? store.save(document) }
        for run in runs.values {
            for pane in run.panes.values where pane.state.isActive { pane.terminal.stop() }
        }
    }

    func showAgents() {
        showTab(.agents)
    }

    private func updateSidebar(selecting item: AnyObject?, expanding project: WorkspaceProject? = nil) {
        sessionIndex = WorkspaceSessionIndex(projects: document.projects, sessions: document.sessions, spaces: document.spaces)
        sidebar.update(document, selecting: item, expanding: project)
    }

    private func refreshAgentOverview() {
        guard activeTab == .agents else { return }
        let entries = agentNavigation().targets.map { target in
            AgentOverviewEntry(id: target.pane.id, sessionID: target.session.record.id,
                               title: target.session.agentTitle(for: target.pane), terminal: target.pane.terminal.view)
        }
        detail.agentOverview.update(entries)
    }

    private func agentNavigation(visibleOnly: Bool = false) -> AgentNavigation {
        AgentNavigation(sessions: Array(runs.values), index: sessionIndex,
                        visibleSessionIDs: visibleOnly && activeTab != .agents ? sidebar.visibleSessionIDs : nil,
                        visiblePaneIDs: visibleOnly && activeTab == .agents ? detail.agentOverview.visiblePaneIDs : nil)
    }

    func showAgent(number: Int) {
        guard let target = agentNavigation(visibleOnly: true)[number] else { return }
        openAgentPane(sessionID: target.session.record.id, paneID: target.pane.id)
    }

    func openAgentPane(sessionID: UUID, paneID: UUID) {
        guard view.window?.attachedSheet == nil, let run = runs[sessionID], run.panes[paneID] != nil else { return }
        leaveTab(restoreSelection: false)
        composer = nil
        sidebar.select(run.record, expanding: run.project)
        if let tab = run.tab(containing: paneID) { run.selectTab(tab.id) }
        render()
        run.layout.focus(paneID)
    }

    func showSettings() {
        showTab(.settings)
    }

    private func showTab(_ tab: WorkspaceTab) {
        guard activeTab != tab, view.window?.attachedSheet == nil else { return }
        if let activeTab { detail.hideTab(activeTab) }
        activeTab = tab
        composer = nil
        sidebar.selectTab(tab)
        detail.showTab(tab)
        if tab == .agents { refreshAgentOverview() }
    }

    func showProjects() {
        guard activeTab != nil, view.window?.attachedSheet == nil else { return }
        leaveTab()
        render(focus: true)
    }

    func cancelShortcutRecording() {
        if activeTab == .settings { detail.cancelShortcutRecording() }
    }

    private func leaveTab(restoreSelection: Bool = true) {
        guard let activeTab else { return }
        self.activeTab = nil
        sidebar.leaveTab(restoreSelection: restoreSelection)
        detail.hideTab(activeTab)
    }

    func newSpace() {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .newSpace
        detail.compose(title: "", prompt: "New space", placeholder: "Space name",
                       fieldLabel: "Space name", button: "Create Space",
                       submit: { [weak self] in self?.createSpace(named: $0) },
                       cancel: { [weak self] in self?.cancelComposer() })
    }

    private func renameProject(_ project: WorkspaceProject) {
        promptForName(title: "Rename Project", name: project.name) { [weak self] name in
            guard let self else { return }
            let previous = project.displayName
            project.displayName = name
            do { try store.save(document) }
            catch { project.displayName = previous; throw error }
        }
    }

    private func renameSpace(_ space: WorkspaceSpace) {
        promptForName(title: "Rename Space", name: space.name) { [weak self] name in
            guard let self else { return }
            let previous = space.name
            space.name = name
            do { try store.save(document) }
            catch { space.name = previous; throw error }
        }
    }

    private func promptForName(title: String, name: String, save: @escaping (String) throws -> Void) {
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

    private func createSpace(named name: String) {
        do {
            let space = try WorkspaceSpace(name: name)
            var updated = document
            updated.spaces.append(space)
            try store.save(updated)
            document = updated
            composer = nil
            updateSidebar(selecting: space)
            render()
        } catch {
            showError("Couldn’t create space", error)
        }
    }

    func addProject(in space: WorkspaceSpace? = nil) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .newProject
        composerConnection = nil
        detail.compose(title: settings.projectsRoot, prompt: "New project", placeholder: "Project name",
                       fieldLabel: "Project name", button: "Create Project",
                       submit: { [weak self] in self?.createProject(named: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browseTitle: "Existing Folder", browse: { [weak self] in self?.attachProject(in: space) },
                       connections: document.connections, onMachine: { [weak self] connection in
                           self?.composerConnection = connection
                           self?.detail.updateHeading(connection?.projectsRoot ?? self?.settings.projectsRoot ?? "")
                       })
    }

    private func createProject(named name: String, in space: WorkspaceSpace?) {
        if let connection = composerConnection {
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.createFolder(connection, name: name) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !isShuttingDown else { return }
                    do { try registerProject(URL(fileURLWithPath: result.get()), in: space, connection: connection) }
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

    private func attachProject(in space: WorkspaceSpace?) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .existingFolder
        composerConnection = nil
        detail.compose(title: "", prompt: "Attach a folder", placeholder: "/Users/you/Projects/my-project",
                       fieldLabel: "Project folder path", button: "Add Project", preferredFieldWidth: 520,
                       submit: { [weak self] in self?.addFolder(at: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browse: { [weak self] in self?.browseForProject(in: space) },
                       connections: document.connections, onMachine: { [weak self] connection in
                           self?.composerConnection = connection
                           self?.detail.updateHeading(connection?.projectsRoot ?? "")
                       })
    }

    private func browseForProject(in space: WorkspaceSpace?) {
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

    private func addFolder(at input: String, in space: WorkspaceSpace?) {
        if let connection = composerConnection {
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.folders(connection, at: input).path }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !isShuttingDown else { return }
                    do { try registerProject(URL(fileURLWithPath: result.get()), in: space, connection: connection) }
                    catch { showError("Couldn’t add project", error) }
                }
            }
            return
        }
        do { try registerProject(ProjectDirectories.existing(input.trimmingCharacters(in: .whitespacesAndNewlines)), in: space) }
        catch { showError("Couldn’t add project", error) }
    }

    @discardableResult
    func registerProject(_ url: URL, in space: WorkspaceSpace?, connection: SSHConnection? = nil) throws -> WorkspaceProject {
        guard !archiveIsMoving(url.path, connectionID: connection?.id) else {
            throw RemoteFailure("Wait for this worktree's archive operation to finish.")
        }
        let path = connection == nil ? url.resolvingSymlinksInPath().standardizedFileURL.path : url.path
        let project: WorkspaceProject
        if let existing = document.projects.first(where: { $0.path == path && $0.connectionID == connection?.id }) {
            project = existing
            if let space { try assign(project, to: space) }
        } else {
            project = WorkspaceProject(path: path, spaceID: space?.id, connectionID: connection?.id)
            var updated = document
            updated.projects.append(project)
            try store.save(updated)
            document = updated
        }
        composer = nil
        updateSidebar(selecting: project, expanding: project)
        render()
        if connection != nil { refreshRemoteSessions(project) }
        return project
    }

    private func performDrop(_ drop: WorkspaceDrop) -> Bool {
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

    private func assign(_ project: WorkspaceProject, to space: WorkspaceSpace?) throws {
        let previous = project.spaceID
        guard previous != space?.id else { return }
        project.spaceID = space?.id
        do { try store.save(document) }
        catch {
            project.spaceID = previous
            throw error
        }
    }

    private func confirmProjectRemoval(_ project: WorkspaceProject) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(project.name)” from Mimpli?"
        alert.informativeText = project.sessions.isEmpty
            ? "Its folder and files will stay on disk."
            : "Mimpli will close its sessions and archive their isolated worktrees. The project folder and its files will stay on disk."
        let remove = alert.addButton(withTitle: "Remove Project")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeProject(project) }
        }
    }

    private func removeProject(_ project: WorkspaceProject, remoteStopped: Bool = false) {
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
                ?? updated.projects.first.map { $0 as AnyObject }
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

    private func cancelComposer() {
        composer = nil
        render(focus: true)
    }

    func newSession() {
        guard view.window?.attachedSheet == nil else { return }
        leaveTab()
        if let project = sidebar.selection as? WorkspaceProject {
            newSession(in: project)
        } else if let record = sidebar.selection as? SessionRecord {
            newSession(in: project(containing: record))
        } else if let space = sidebar.selection as? WorkspaceSpace {
            let projects = document.projects.filter { $0.spaceID == space.id }
            if projects.count == 1, let project = projects.first { newSession(in: project) }
            else if projects.isEmpty { addProject(in: space) }
        } else if document.projects.count == 1, let project = document.projects.first {
            newSession(in: project)
        } else {
            newTerminal()
        }
    }

    private func newTerminal() { newSession(in: nil) }

    private func newIsolatedSession(in project: WorkspaceProject) {
        guard canSave, view.window?.attachedSheet == nil, !preparingWorktrees.contains(project.id) else { return }
        let id = UUID()
        let path = project.path
        let projectID = project.id
        let root = store.url.deletingLastPathComponent().appendingPathComponent("Worktrees", isDirectory: true)
        let connection = document.connections.first { $0.id == project.connectionID }
        guard project.connectionID == nil || connection != nil else {
            showError("Couldn’t create isolated terminal", RemoteFailure("This project’s SSH connection is missing."))
            return
        }
        preparingWorktrees.insert(projectID)
        updateSidebar(selecting: sidebar.selection as AnyObject?)
        worktreeQueue.async { [weak self] in
            let result = Result {
                if let connection {
                    return try RemoteExecution.createWorktree(connection, projectPath: path, projectID: projectID, sessionID: id)
                }
                return try GitWorktree.create(projectPath: path, projectID: projectID, sessionID: id, under: root)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                preparingWorktrees.remove(projectID)
                updateSidebar(selecting: sidebar.selection as AnyObject?)
                guard !isShuttingDown else { return }
                switch result {
                case .success(let creation):
                    guard document.projects.contains(where: { $0.id == projectID }) else {
                        showError("Isolated copy retained", GitWorktree.Failure(message: creation.workspace.path))
                        return
                    }
                    newSession(in: project, id: id, workspace: creation.workspace)
                    if creation.sourceHasChanges {
                        runs[id]?.focusedPane?.terminal.showMessage("This copy starts at \(creation.workspace.baseCommit.prefix(7)). Uncommitted files and changes were not copied.")
                    }
                case .failure(let error): showError("Couldn’t create isolated terminal", error)
                }
            }
        }
    }

    private func newSession(in project: WorkspaceProject?, id: UUID = UUID(), workspace: IsolatedWorkspace? = nil) {
        guard canSave, workspace != nil || view.window?.attachedSheet == nil else { return }
        leaveTab()
        let record = SessionRecord(id: id, title: defaultTitle(in: project, isolated: workspace != nil), workspace: workspace)
        record.connectionID = project?.connectionID
        if project?.connectionID != nil { record.directory = project?.path }
        if project?.connectionID != nil { record.remoteProjectPath = project?.path }
        if let project { project.sessions.append(record) }
        else { document.sessions.append(record) }
        do {
            try store.save(document)
        } catch {
            if let project { project.sessions.removeLast() }
            else { document.sessions.removeLast() }
            if let workspace {
                showError("Couldn’t save session", GitWorktree.Failure(message: "\(error.localizedDescription)\nThe isolated copy is retained at \(workspace.path)."))
            } else { showError("Couldn’t save session", error) }
            return
        }
        composer = nil
        updateSidebar(selecting: record, expanding: project)
        render(focus: true)
    }

    private func deleteSession(_ record: SessionRecord, remoteStopped: Bool = false) {
        guard canSave, let location = sessionIndex[record.id] else { return }
        if !remoteStopped, endRemoteSessions([record], in: location.project, then: { [weak self] in
            self?.deleteSession(record, remoteStopped: true)
        }) { return }
        let project = location.project
        let siblings = project?.sessions ?? document.sessions
        guard let index = siblings.firstIndex(where: { $0.id == record.id }) else { return }
        let visibleSiblings = project?.sessions ?? document.sessions.filter { $0.spaceID == record.spaceID }
        let selectionIndex = visibleSiblings.firstIndex { $0.id == record.id } ?? 0
        let wasSelected = isSelected(record)
        let previousSelection = sidebar.selection as AnyObject?
        let previousArchives = document.archivedWorktrees
        if let project { project.sessions.remove(at: index) }
        else { document.sessions.remove(at: index) }
        retainWorktreeArchives([record], project: project, in: &document)
        do {
            try store.save(document)
        } catch {
            if let project { project.sessions.insert(record, at: index) }
            else { document.sessions.insert(record, at: index) }
            document.archivedWorktrees = previousArchives
            showError("Couldn’t delete session", error)
            return
        }

        let hadAgents = runs[record.id]?.hasAgents == true
        discardSession(record)
        refreshWorktreeArchives(for: [record])
        let selection: AnyObject?
        if wasSelected {
            let remaining = project?.sessions ?? document.sessions.filter { $0.spaceID == record.spaceID }
            selection = remaining.isEmpty
                ? project.map { $0 as AnyObject } ?? document.space(withID: record.spaceID)
                : remaining[min(selectionIndex, remaining.count - 1)]
        } else {
            selection = previousSelection
        }
        updateSidebar(selecting: selection)
        if hadAgents { refreshAgentOverview() }
        render(focus: wasSelected)
    }

    func discardSession(_ record: SessionRecord) {
        detail.agentOverview.forgetHiddenPane(record.id)
        guard let run = runs.removeValue(forKey: record.id) else { return }
        for pane in run.panes.values {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            pane.terminal.onExit = nil
            pane.terminal.stop()
            if pane.id != record.id { detail.agentOverview.forgetHiddenPane(pane.id) }
        }
    }

    func defaultTitle(in project: WorkspaceProject?, isolated: Bool = false) -> String {
        let titles = Set((project?.sessions ?? document.sessions).map(\.title))
        let base = isolated ? "Isolated Terminal" : "Terminal"
        if !titles.contains(base) { return base }
        var index = 2
        while titles.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    private func openShell(_ record: SessionRecord, in project: WorkspaceProject?) {
        guard !isShuttingDown, runs[record.id] == nil else { return }
        let connectionID = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
        let connection = document.connections.first { $0.id == connectionID }
        guard connectionID == nil || connection != nil else {
            showError("Couldn’t open remote terminal", RemoteFailure("This session’s SSH connection is missing."))
            return
        }
        let run = WorkspaceSession(record: record, project: project, appearance: settings.terminalAppearance, connection: connection)
        runs[record.id] = run
        for tab in run.terminalTabs { configureLayout(tab.layout, in: run) }
        refresh(record, focus: true)
        if connection != nil {
            for pane in run.panes.values { launch(pane, in: run) }
        } else if let pane = run.focusedPane {
            launch(pane, in: run)
        }
    }

    func configureLayout(_ layout: TerminalSplitView, in run: WorkspaceSession) {
        layout.onActivePaneChanged = { [weak self, weak run] id in
            guard let self, let run, let pane = run.panes[id] else { return }
            if pane.state == .saved { launch(pane, in: run) }
            persistTerminalState(run)
        }
        layout.onSplit = { [weak self, weak run] id, direction in
            guard let self, let run, let pane = run.addPane(beside: id, direction: direction) else { return }
            launch(pane, in: run)
            refresh(run.record)
        }
        layout.onClosePane = { [weak self, weak run] id in
            guard let self, let run, let pane = run.panes[id] else { return }
            removePane(pane, from: run)
        }
    }

    private var selectedRun: WorkspaceSession? {
        guard activeTab == nil, composer == nil, let record = sidebar.selection as? SessionRecord else { return nil }
        return runs[record.id]
    }

    private func newTerminalTab() {
        guard view.window?.attachedSheet == nil, let run = selectedRun else { return }
        let pane = run.addTerminalTab()
        configureLayout(run.layout, in: run)
        render(focus: true)
        launch(pane, in: run)
    }

    private func selectTerminalTab(_ id: UUID) {
        guard view.window?.attachedSheet == nil, let run = selectedRun, run.selectTab(id) else { return }
        render(focus: true)
        persistTerminalState(run)
    }

    private func closeTerminalTab(_ id: UUID, remoteStopped: Bool = false) {
        guard view.window?.attachedSheet == nil, let run = selectedRun else { return }
        if !remoteStopped, let connection = run.connection,
           let tab = run.terminalTabs.first(where: { $0.id == id }), run.terminalTabs.count > 1 {
            endRemotePanes(connection, ids: Array(tab.paneIDs)) { [weak self] in
                guard let self, runs[run.record.id] === run else { return }
                finishClosingTab(id, in: run)
            }
            return
        }
        finishClosingTab(id, in: run)
    }

    func finishClosingTab(_ id: UUID, in run: WorkspaceSession) {
        let removed = run.removeTab(id)
        guard !removed.isEmpty else { return }
        for pane in removed {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            pane.terminal.onExit = nil
            pane.terminal.stop()
            detail.agentOverview.forgetHiddenPane(pane.id)
        }
        refreshAgentOverview()
        refresh(run.record, focus: true)
    }

    func launch(_ pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, !pane.hasLaunched else { return }
        pane.hasLaunched = true
        pane.state = .running
        pane.terminal.onProgramUpdate = { [weak self, weak run, weak pane] program, title in
            guard let self, let run, let pane else { return }
            updateProgram(program, title: title, for: pane, in: run)
        }
        pane.terminal.onExit = { [weak self, weak run, weak pane] status in
            guard let self, let run, let pane else { return }
            shellExited(pane, in: run, status: status)
        }

        if let connection = run.connection {
            pane.terminal.showMessage("Connecting to \(connection.name)…")
            remoteQueue.async { [weak self, weak run, weak pane] in
                let result = Result { try RemoteExecution.prepare(connection) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let run, let pane, !isShuttingDown,
                          runs[run.record.id] === run, run.panes[pane.id] === pane, pane.state == .running else { return }
                    do {
                        try result.get()
                        try pane.terminal.launch(shell: "/usr/bin/ssh", directory: NSHomeDirectory(), arguments:
                            connection.arguments(interactive: true) + [RemoteExecution.terminalCommand(directory: run.workingDirectory, paneID: pane.id)])
                    } catch {
                        pane.state = .failed
                        pane.terminal.showMessage(error.localizedDescription + " Choose Reconnect from the session menu to retry.")
                        refresh(run.record)
                    }
                }
            }
            return
        }
        do {
            let directory = pane.savedDirectory ?? run.workingDirectory
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw CocoaError(.fileNoSuchFile) }
            let environment = try AgentBrowserCoordinator.shared.environment(session: pane.id, label: run.agentTitle(for: pane))
                .merging(MimpliControlCoordinator.shared.environment) { _, control in control }
                .merging(["MIMPLI_PANE_ID": pane.id.uuidString]) { _, value in value }
            let shell = TerminalPane.loginShell
            let arguments = pane.resumeCodexThreadID.map {
                AgentCommands.resumeArguments(thread: $0, directory: directory, shell: shell)
            }
            try pane.terminal.launch(shell: shell, directory: directory, environment: environment, arguments: arguments)
        } catch {
            pane.state = .failed
            pane.terminal.showMessage("Couldn’t open a shell: \(error.localizedDescription)")
            refresh(run.record)
        }
    }

    private func updateProgram(_ program: TerminalProgramStatus?, title: String?,
                               for pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, pane.state == .running, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        let wasAgent = pane.showsInAgentOverview
        let statusChanged = pane.program != program
        let previousThreadID = pane.codexThreadID
        let previousPrefix = pane.codexThreadPrefix
        let previousApplication = pane.program?.application
        pane.program = program
        if program?.application != "codex" { pane.codexThreadID = nil }
        let titleChanged = title.map { updateConversationTitle($0, for: pane, in: run) } ?? false
        // Some Codex titles omit the UUID. The foreground job's open rollout
        // identifies this pane's conversation without choosing another session.
        if run.connection == nil, program?.application == "codex",
           let id = CodexProcessIdentity.thread(in: pane.terminal.foregroundFilePaths), pane.codexThreadID != id {
            if !titleChanged { pane.conversationTitle = nil }
            pane.codexThreadID = id
            pane.codexThreadPrefix = nil
        }
        let metadataChanged = refreshAgentMetadata(in: run)
        if program?.application == "codex", pane.codexThreadID != nil {
            pane.resumeCodexThreadID = nil
        } else if previousApplication == "codex", program?.application != "codex" {
            pane.resumeCodexThreadID = nil
        }
        let mayHaveNewTitle = statusChanged && (program?.state == .working || program?.state == .done)
        if let prefix = pane.codexThreadPrefix, pane.codexThreadID == nil,
           prefix != previousPrefix || mayHaveNewTitle {
            loadCodexIdentity(prefix, for: pane, in: run)
        }
        if let id = pane.codexThreadID, id != previousThreadID || (pane.conversationTitle == nil && mayHaveNewTitle) {
            loadCodexTitle(id, for: pane, in: run)
        }
        if statusChanged || titleChanged || metadataChanged { sidebar.refresh(run.record) }
        if run.connection == nil { persistTerminalState(run) }
        if wasAgent != pane.showsInAgentOverview {
            refreshAgentOverview()
        } else if titleChanged || metadataChanged, activeTab == .agents {
            detail.agentOverview.updateTitle(run.agentTitle(for: pane), for: pane.id)
        }
    }

    private func updateConversationTitle(_ title: String, for pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        let conversation: String?
        switch pane.program?.application {
        case "codex":
            switch CodexTerminalTitle.conversation(in: title, projectNames: run.codexProjectNames) {
            case .name(let name):
                conversation = name
            case .thread(let id):
                pane.codexThreadPrefix = nil
                if pane.codexThreadID != id { pane.conversationTitle = nil }
                pane.codexThreadID = id
                return false
            case .threadPrefix(let prefix):
                pane.codexThreadPrefix = prefix
                if pane.codexThreadID?.uuidString.lowercased().hasPrefix(prefix) != true {
                    pane.codexThreadID = nil
                }
                return false
            case nil:
                if title == "codex" { pane.codexThreadID = nil; pane.codexThreadPrefix = nil }
                return false
            }
        case "claude", "claude-code":
            conversation = ClaudeCodeIntegration.conversation(in: title, reportedStatus: true)
        default: conversation = nil
        }
        guard let conversation else { return false }
        return saveConversationTitle(conversation, for: pane, in: run)
    }

    private func loadCodexTitle(_ id: UUID, for pane: WorkspacePane, in run: WorkspaceSession) {
        let store = codexTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            let title: String?
            if let connection = run?.connection {
                let script = """
                import json, os, sys
                path = os.path.join(os.environ.get('CODEX_HOME', os.path.expanduser('~/.codex')), 'session_index.jsonl')
                title = ''
                if os.path.isfile(path):
                    for line in open(path):
                        try: row = json.loads(line)
                        except ValueError: continue
                        if row.get('id') == sys.argv[1]: title = row.get('thread_name', '')
                print(title)
                """
                title = (try? RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", script, id.uuidString.lowercased()])))
                    .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            } else { title = store.title(for: id) }
            guard let title, !title.isEmpty else { return }
            DispatchQueue.main.async { [weak self, weak pane, weak run] in
                guard let self, let pane, let run, pane.codexThreadID == id, pane.state == .running,
                      pane.program?.application == "codex",
                      runs[run.record.id] === run, run.panes[pane.id] === pane,
                      saveConversationTitle(title, for: pane, in: run) else { return }
                sidebar.refresh(run.record)
                    if activeTab == .agents { detail.agentOverview.updateTitle(run.agentTitle(for: pane), for: pane.id) }
            }
        }
    }

    private func loadCodexIdentity(_ prefix: String, for pane: WorkspacePane, in run: WorkspaceSession) {
        let titles = codexTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            let id = titles.thread(matching: prefix)
            DispatchQueue.main.async { [weak self] in
                guard let self, let pane, let run, let id, !isShuttingDown,
                      runs[run.record.id] === run, run.panes[pane.id] === pane,
                      pane.state == .running, pane.program?.application == "codex",
                      pane.codexThreadPrefix == prefix else { return }
                pane.codexThreadID = id
                pane.resumeCodexThreadID = nil
                persistTerminalState(run)
                loadCodexTitle(id, for: pane, in: run)
            }
        }
    }

    private func saveConversationTitle(_ conversation: String, for pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        guard pane.conversationTitle != conversation else { return false }
        pane.conversationTitle = conversation
        if run.record.conversationTitle != conversation {
            run.record.conversationTitle = conversation
            if canSave {
                do { try store.save(document); publishRemoteSession(run) }
                catch { NSLog("Mimpli couldn’t save the session title: %@", error.localizedDescription) }
            }
        }
        return true
    }

    private func shellExited(_ pane: WorkspacePane, in run: WorkspaceSession, status: Int32) {
        guard !isShuttingDown, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        if run.connection != nil {
            pane.state = .failed
            pane.program = nil
            pane.terminal.showMessage("Disconnected. Choose Reconnect from the session menu to return to this remote terminal.")
            refreshAgentOverview()
            refresh(run.record)
            return
        }
        if pane.restartRequested {
            restartPane(pane, in: run)
            return
        }
        if run.panes.count > 1 {
            removePane(pane, from: run)
            return
        }

        let wasAgent = pane.showsInAgentOverview
        if composer == nil, isSelected(run.record) {
            let stopped = pane.state == .stopping
            if stopped || !pane.restartedAfterExit || pane.terminal.hasUserInput {
                restartPane(pane, in: run, restartedAfterExit: !stopped)
                return
            }
            pane.state = .failed
            pane.terminal.showMessage("Shell exited again before receiving input (\(ProcessExit.description(status))). Choose Open Shell from the session menu to retry.")
        } else {
            runs.removeValue(forKey: run.record.id)
            if pane.id != run.record.id { detail.agentOverview.forgetHiddenPane(pane.id) }
        }
        if wasAgent { refreshAgentOverview() }
        refresh(run.record)
    }

    private func restartPane(_ pane: WorkspacePane, in run: WorkspaceSession, restartedAfterExit: Bool = false) {
        let replacement = run.replace(pane, restartedAfterExit: restartedAfterExit)
        if pane.showsInAgentOverview { refreshAgentOverview() }
        refresh(run.record, focus: run.layout.activeID == pane.id)
        launch(replacement, in: run)
    }

    func removePane(_ pane: WorkspacePane, from run: WorkspaceSession, remoteStopped: Bool = false) {
        guard run.panes.count > 1 else { return }
        if !remoteStopped, let connection = run.connection {
            endRemotePanes(connection, ids: [pane.id]) { [weak self] in
                self?.removePane(pane, from: run, remoteStopped: true)
            }
            return
        }
        AgentBrowserCoordinator.shared.revoke(pane.id)
        pane.terminal.onExit = nil
        pane.terminal.stop()
        run.removePane(pane)
        detail.agentOverview.forgetHiddenPane(pane.id)
        if pane.showsInAgentOverview || (run.panes.count == 1 && run.hasAgents) { refreshAgentOverview() }
        refresh(run.record)
    }

    private func sessionActionLabel(_ record: SessionRecord) -> String? {
        if record.connectionID != nil {
            return runs[record.id]?.hasActiveShell == true ? "Disconnect" : "Reconnect"
        }
        guard let run = runs[record.id] else { return "Open Shell" }
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running: return run.panes.count > 1 ? "Restart Pane" : "Restart Shell"
            case .stopping: return nil
            case .failed: return "Open Shell"
            case .saved: return "Open Shell"
            }
        }
        if run.panes.values.contains(where: { $0.state == .running }) {
            return run.panes.count > 1 ? "Stop Session" : "Stop Shell"
        }
        return run.hasActiveShell ? nil : "Open Shell"
    }

    private func performSessionAction(_ record: SessionRecord) {
        guard let run = runs[record.id] else {
            if let location = sessionIndex[record.id] { openShell(record, in: location.project) }
            return
        }
        if run.connection != nil {
            if run.hasActiveShell { stopPanes(Array(run.panes.values), in: run) }
            else { for pane in Array(run.panes.values) { restartPane(pane, in: run) } }
            return
        }
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running:
                pane.restartRequested = true
                stopPanes([pane], in: run)
            case .failed: restartPane(pane, in: run)
            case .saved: launch(pane, in: run)
            case .stopping: break
            }
        } else if run.hasActiveShell {
            stopPanes(Array(run.panes.values), in: run)
        } else if let pane = run.focusedPane {
            restartPane(pane, in: run)
        }
    }

    private func stopPanes(_ panes: [WorkspacePane], in run: WorkspaceSession) {
        let hadAgents = panes.contains(where: \.showsInAgentOverview)
        for pane in panes where pane.state == .running {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            pane.state = .stopping
            pane.terminal.stop()
            if run.connection != nil { pane.state = .failed }
        }
        if hadAgents { refreshAgentOverview() }
        refresh(run.record)
    }

    private func refresh(_ record: SessionRecord, focus: Bool = false) {
        if let run = runs[record.id] { persistTerminalState(run); refreshAgentMetadata(in: run) }
        sidebar.refresh(record)
        if isSelected(record) { render(focus: focus) }
    }

    private func persistTerminalState(_ run: WorkspaceSession) {
        guard canSave else { return }
        let changed = run.connection == nil ? run.saveLocalState() : run.saveRemoteLayout()
        guard changed else { return }
        do { try store.save(document); publishRemoteSession(run) }
        catch { showError("Couldn’t save terminals", error) }
    }

    private func publishRemoteSession(_ run: WorkspaceSession) {
        guard let connection = run.connection else { return }
        let id = run.record.id
        do {
            let data = try RemoteSessionCatalog.encode(run.record, projectPath: run.record.remoteProjectPath ?? run.workingDirectory)
            remoteQueue.async {
                do { try RemoteSessionCatalog.publish(connection, id: id, data: data) }
                catch { NSLog("Mimpli couldn’t publish its remote session: %@", error.localizedDescription) }
            }
        } catch { NSLog("Mimpli couldn’t encode its remote session: %@", error.localizedDescription) }
    }

    private func refreshRemoteSessions(_ project: WorkspaceProject) {
        guard let connection = document.connections.first(where: { $0.id == project.connectionID }) else { return }
        let path = project.path
        remoteQueue.async { [weak self] in
            let result = Result { try RemoteSessionCatalog.sessions(connection, projectPath: path) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !isShuttingDown, document.projects.contains(where: { $0 === project }) else { return }
                do {
                    let records = try result.get()
                    let existing = Set((document.sessions + document.projects.flatMap(\.sessions)).map(\.id))
                    let additions = records.filter { !existing.contains($0.id) }
                    for record in additions {
                        record.connectionID = connection.id
                        record.spaceID = nil
                        record.remoteProjectPath = path
                        _ = record.clearAgentMetadata()
                    }
                    project.sessions += additions
                    do { try store.save(document) }
                    catch { project.sessions.removeAll { item in additions.contains { $0 === item } }; throw error }
                    updateSidebar(selecting: sidebar.selection as AnyObject?, expanding: project)
                    render()
                } catch { showError("Couldn’t refresh remote sessions", error) }
            }
        }
    }

    /// Removing a remote item ends its remote processes. Quitting or Disconnect only detaches.
    private func endRemoteSessions(_ records: [SessionRecord], in project: WorkspaceProject?, then done: @escaping () -> Void) -> Bool {
        let targets: [(SSHConnection, [UUID], UUID)] = records.compactMap { record in
            let id = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
            guard let connection = document.connections.first(where: { $0.id == id }) else { return nil }
            let ids = runs[record.id].map { Array($0.panes.keys) }
                ?? record.remoteTabs.map { $0.flatMap { $0.layout.paneIDs } } ?? [record.id]
            return (connection, ids, record.id)
        }
        guard !targets.isEmpty else { return false }
        let ids = Set(targets.flatMap(\.1))
        guard endingRemotePanes.isDisjoint(with: ids) else { return true }
        endingRemotePanes.formUnion(ids)
        remoteQueue.async { [weak self] in
            let result = Result { for (connection, ids, id) in targets {
                try RemoteExecution.terminate(connection, panes: ids)
                try RemoteSessionCatalog.remove(connection, id: id)
            } }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                endingRemotePanes.subtract(ids)
                do { try result.get(); done() }
                catch { showError("Couldn’t stop remote sessions", error) }
            }
        }
        return true
    }

    private func endRemotePanes(_ connection: SSHConnection, ids: [UUID], then done: @escaping () -> Void) {
        guard endingRemotePanes.isDisjoint(with: ids) else { return }
        endingRemotePanes.formUnion(ids)
        remoteQueue.async { [weak self] in
            let result = Result { try RemoteExecution.terminate(connection, panes: ids) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                endingRemotePanes.subtract(ids)
                do { try result.get(); done() }
                catch { showError("Couldn’t close remote terminal", error) }
            }
        }
    }

    @discardableResult
    private func refreshAgentMetadata(in run: WorkspaceSession) -> Bool {
        guard run.refreshAgentMetadata() else { return false }
        if canSave {
            do { try store.save(document) }
            catch { NSLog("Mimpli couldn’t save the session agent metadata: %@", error.localizedDescription) }
        }
        return true
    }

    private func isSelected(_ record: SessionRecord) -> Bool {
        (sidebar.selection as? SessionRecord)?.id == record.id
    }

    private func project(containing record: SessionRecord) -> WorkspaceProject? {
        sessionIndex[record.id]?.project
    }

    private func presentation(for record: SessionRecord) -> SessionPresentation? {
        guard let run = runs[record.id], let program = displayedProgram(in: run) else { return nil }
        let name = agentName(program.application)
        switch program.state {
        case .working:
            return .init(label: "\(name) is working", symbol: "", color: WorkspaceTheme.accent, animates: true)
        case .blocked:
            return .init(label: "\(name) is waiting for input", symbol: "questionmark", color: WorkspaceTheme.attention)
        case .done:
            return .init(label: "\(name) finished the response", symbol: "questionmark", color: WorkspaceTheme.attention)
        default:
            return nil
        }
    }

    private func displayedProgram(in run: WorkspaceSession) -> TerminalProgramStatus? {
        var displayed: TerminalProgramStatus?
        var highest = 0
        var earliest = Int.max
        for pane in run.panes.values where pane.state == .running {
            guard let program = pane.program else { continue }
            let priority: Int
            switch program.state {
            case .blocked: priority = 3
            case .working: priority = 2
            case .done: priority = 1
            default: continue
            }
            if priority > highest || (priority == highest && pane.number < earliest) {
                displayed = program
                highest = priority
                earliest = pane.number
            }
        }
        return displayed
    }

    private func agentName(_ application: String) -> String {
        switch application {
        case "codex": return "Codex"
        case "claude", "claude-code": return "Claude Code"
        default: return application
        }
    }

    private func render(focus: Bool = false) {
        guard composer == nil, activeTab == nil else { return }
        if let record = sidebar.selection as? SessionRecord, let location = sessionIndex[record.id] {
            guard let run = runs[record.id] else {
                openShell(record, in: location.project)
                return
            }
            detail.terminalTabs.browserAvailable = run.connection == nil
            detail.terminalTabs.update(run.terminalTabs.map { .init(id: $0.id, title: $0.title) },
                                       selectedID: run.selectedTabID)
            detail.show(terminals: run.layout, focus: focus)
            if let pane = run.focusedPane, pane.state == .saved { launch(pane, in: run) }
        } else if let project = sidebar.selection as? WorkspaceProject {
            detail.show(placeholder: project.sessions.isEmpty ? "No sessions yet" : "Select a session",
                        button: "New Session", perform: { [weak self] in self?.newSession(in: project) })
        } else if let space = sidebar.selection as? WorkspaceSpace {
            detail.show(placeholder: space.name, button: "New Project",
                        perform: { [weak self] in self?.addProject(in: space) },
                        secondaryButton: "Existing Folder…",
                        secondaryPerform: { [weak self] in self?.attachProject(in: space) })
        } else {
            detail.show(placeholder: canSave ? "" : "Projects unavailable",
                        button: canSave ? "New Project" : nil, perform: { [weak self] in self?.addProject() },
                        secondaryButton: canSave ? "Existing Folder…" : nil,
                        secondaryPerform: { [weak self] in self?.attachProject(in: nil) })
        }
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let window = view.window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    /// Shared UI refresh for successful native control operations.
    func controlRefresh(selecting item: AnyObject?, expanding project: WorkspaceProject? = nil) {
        leaveTab(restoreSelection: false)
        composer = nil
        updateSidebar(selecting: item, expanding: project)
        refreshAgentOverview()
        render(focus: false)
    }

    var controlView: String {
        if let activeTab { return activeTab == .agents ? "agents" : "settings" }
        return composer == nil ? "projects" : "composer"
    }
}

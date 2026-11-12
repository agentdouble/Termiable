import AppKit
import Darwin
import TerminalCore

final class WorkspaceController: NSSplitViewController {
    private let sidebar = ProjectSidebar()
    private let detail: WorkspaceDetail
    private let store = WorkspaceStore()
    private let codexTitles = CodexConversationStore()
    private let codexTitleQueue = DispatchQueue(label: "Termia.CodexTitles", qos: .utility)
    private let worktreeQueue = DispatchQueue(label: "Termish.Worktrees", qos: .userInitiated)
    private var preparingWorktrees: Set<UUID> = []
    private let settings: TermiaSettings
    private var document = WorkspaceDocument()
    private var sessionIndex = WorkspaceSessionIndex()
    private var runs: [UUID: WorkspaceSession] = [:]
    private var canSave = true
    private var isShuttingDown = false
    private var activeTab: WorkspaceTab?
    private enum Composer { case newProject, existingFolder, newSpace }
    private var composer: Composer?

    init(settings: TermiaSettings) {
        self.settings = settings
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
        sidebar.isPreparingWorktree = { [weak self] project in self?.preparingWorktrees.contains(project.id) == true }
        sidebar.onDeleteSession = { [weak self] record in self?.deleteSession(record) }
        sidebar.onSelection = { [weak self] _ in
            guard let self else { return }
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
            let initial = document.projects.first.map { $0 as AnyObject } ?? document.sessions.first
            updateSidebar(selecting: initial)
        } catch {
            canSave = false
            showError("Couldn’t open projects", error)
        }
        render()
    }

    func stopAll() {
        isShuttingDown = true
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

    private func openAgentPane(sessionID: UUID, paneID: UUID) {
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
        detail.compose(title: settings.projectsRoot, prompt: "New project", placeholder: "Project name",
                       fieldLabel: "Project name", button: "Create Project",
                       submit: { [weak self] in self?.createProject(named: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browseTitle: "Existing Folder", browse: { [weak self] in self?.attachProject(in: space) })
    }

    private func createProject(named name: String, in space: WorkspaceSpace?) {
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
        detail.compose(title: "", prompt: "Attach a folder", placeholder: "/Users/you/Projects/my-project",
                       fieldLabel: "Project folder path", button: "Add Project", preferredFieldWidth: 520,
                       submit: { [weak self] in self?.addFolder(at: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browse: { [weak self] in self?.browseForProject(in: space) })
    }

    private func browseForProject(in space: WorkspaceSpace?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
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
        do { try registerProject(ProjectDirectories.existing(input.trimmingCharacters(in: .whitespacesAndNewlines)), in: space) }
        catch { showError("Couldn’t add project", error) }
    }

    private func registerProject(_ url: URL, in space: WorkspaceSpace?) throws {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let project: WorkspaceProject
        if let existing = document.projects.first(where: { $0.path == path }) {
            project = existing
            if let space { try assign(project, to: space) }
        } else {
            project = WorkspaceProject(path: path, spaceID: space?.id)
            var updated = document
            updated.projects.append(project)
            try store.save(updated)
            document = updated
        }
        composer = nil
        updateSidebar(selecting: project, expanding: project)
        render()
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
        alert.messageText = "Remove “\(project.name)” from Termish?"
        alert.informativeText = project.sessions.isEmpty
            ? "Its folder and files will stay on disk."
            : "Termish will remove its sessions and close any running shells. Its folder and files will stay on disk."
        let remove = alert.addButton(withTitle: "Remove Project")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeProject(project) }
        }
    }

    private func removeProject(_ project: WorkspaceProject) {
        guard let index = document.projects.firstIndex(where: { $0 === project }) else { return }
        var updated = document
        updated.projects.remove(at: index)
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
        preparingWorktrees.insert(projectID)
        updateSidebar(selecting: sidebar.selection as AnyObject?)
        worktreeQueue.async { [weak self] in
            let result = Result { try GitWorktree.create(projectPath: path, projectID: projectID,
                                                        sessionID: id, under: root) }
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

    private func deleteSession(_ record: SessionRecord) {
        guard canSave, let location = sessionIndex[record.id] else { return }
        let project = location.project
        let siblings = project?.sessions ?? document.sessions
        guard let index = siblings.firstIndex(where: { $0.id == record.id }) else { return }
        let visibleSiblings = project?.sessions ?? document.sessions.filter { $0.spaceID == record.spaceID }
        let selectionIndex = visibleSiblings.firstIndex { $0.id == record.id } ?? 0
        let wasSelected = isSelected(record)
        let previousSelection = sidebar.selection as AnyObject?
        if let project { project.sessions.remove(at: index) }
        else { document.sessions.remove(at: index) }
        do {
            try store.save(document)
        } catch {
            if let project { project.sessions.insert(record, at: index) }
            else { document.sessions.insert(record, at: index) }
            showError("Couldn’t delete session", error)
            return
        }

        let hadAgents = runs[record.id]?.hasAgents == true
        discardSession(record)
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

    private func discardSession(_ record: SessionRecord) {
        detail.agentOverview.forgetHiddenPane(record.id)
        guard let run = runs.removeValue(forKey: record.id) else { return }
        for pane in run.panes.values {
            pane.terminal.onExit = nil
            pane.terminal.stop()
            if pane.id != record.id { detail.agentOverview.forgetHiddenPane(pane.id) }
        }
    }

    private func defaultTitle(in project: WorkspaceProject?, isolated: Bool = false) -> String {
        let titles = Set((project?.sessions ?? document.sessions).map(\.title))
        let base = isolated ? "Isolated Terminal" : "Terminal"
        if !titles.contains(base) { return base }
        var index = 2
        while titles.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    private func openShell(_ record: SessionRecord, in project: WorkspaceProject?) {
        guard !isShuttingDown, runs[record.id] == nil else { return }
        let run = WorkspaceSession(record: record, project: project, appearance: settings.terminalAppearance)
        runs[record.id] = run
        configureLayout(run.layout, in: run)
        refresh(record, focus: true)
        if let pane = run.focusedPane { launch(pane, in: run) }
    }

    private func configureLayout(_ layout: TerminalSplitView, in run: WorkspaceSession) {
        layout.onSplit = { [weak self, weak run] id, direction in
            guard let self, let run, let pane = run.addPane(beside: id, direction: direction) else { return }
            launch(pane, in: run)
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
    }

    private func closeTerminalTab(_ id: UUID) {
        guard view.window?.attachedSheet == nil, let run = selectedRun else { return }
        let removed = run.removeTab(id)
        guard !removed.isEmpty else { return }
        for pane in removed {
            pane.terminal.onExit = nil
            pane.terminal.stop()
            detail.agentOverview.forgetHiddenPane(pane.id)
        }
        refreshAgentOverview()
        refresh(run.record, focus: true)
    }

    private func launch(_ pane: WorkspacePane, in run: WorkspaceSession) {
        pane.terminal.onProgramUpdate = { [weak self, weak run, weak pane] program, title in
            guard let self, let run, let pane else { return }
            updateProgram(program, title: title, for: pane, in: run)
        }
        pane.terminal.onExit = { [weak self, weak run, weak pane] status in
            guard let self, let run, let pane else { return }
            shellExited(pane, in: run, status: status)
        }

        do {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: run.workingDirectory, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw CocoaError(.fileNoSuchFile) }
            try pane.terminal.launch(shell: TerminalPane.loginShell, directory: run.workingDirectory)
        } catch {
            pane.state = .failed
            pane.terminal.showMessage("Couldn’t open a shell: \(error.localizedDescription)")
            refresh(run.record)
        }
    }

    private func updateProgram(_ program: TerminalProgramStatus?, title: String?,
                               for pane: WorkspacePane, in run: WorkspaceSession) {
        guard pane.state == .running, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        let wasAgent = pane.showsInAgentOverview
        let statusChanged = pane.program != program
        let previousThreadID = pane.codexThreadID
        pane.program = program
        let metadataChanged = refreshAgentMetadata(in: run)
        if program?.application != "codex" { pane.codexThreadID = nil }
        let titleChanged = title.map { updateConversationTitle($0, for: pane, in: run) } ?? false
        let mayHaveNewTitle = statusChanged && (program?.state == .working || program?.state == .done)
        if let id = pane.codexThreadID, id != previousThreadID || (pane.conversationTitle == nil && mayHaveNewTitle) {
            loadCodexTitle(id, for: pane, in: run)
        }
        if statusChanged || titleChanged || metadataChanged { sidebar.refresh(run.record) }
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
                pane.codexThreadID = nil
                conversation = name
            case .thread(let id):
                if pane.codexThreadID != id { pane.conversationTitle = nil }
                pane.codexThreadID = id
                return false
            case nil:
                if title == "codex" { pane.codexThreadID = nil }
                return false
            }
        case "claude", "claude-code":
            conversation = ClaudeCodeIntegration.conversation(in: title, nativeStatus: pane.program?.application == "claude-code")
        default: conversation = nil
        }
        guard let conversation else { return false }
        return saveConversationTitle(conversation, for: pane, in: run)
    }

    private func loadCodexTitle(_ id: UUID, for pane: WorkspacePane, in run: WorkspaceSession) {
        let store = codexTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            guard let title = store.title(for: id) else { return }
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

    private func saveConversationTitle(_ conversation: String, for pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        guard pane.conversationTitle != conversation else { return false }
        pane.conversationTitle = conversation
        if run.record.conversationTitle != conversation {
            run.record.conversationTitle = conversation
            if canSave {
                do { try store.save(document) }
                catch { NSLog("Termish couldn’t save the session title: %@", error.localizedDescription) }
            }
        }
        return true
    }

    private func shellExited(_ pane: WorkspacePane, in run: WorkspaceSession, status: Int32) {
        guard !isShuttingDown, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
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

    private func removePane(_ pane: WorkspacePane, from run: WorkspaceSession) {
        guard run.panes.count > 1 else { return }
        pane.terminal.onExit = nil
        pane.terminal.stop()
        run.removePane(pane)
        detail.agentOverview.forgetHiddenPane(pane.id)
        if pane.showsInAgentOverview || (run.panes.count == 1 && run.hasAgents) { refreshAgentOverview() }
        refresh(run.record)
    }

    private func sessionActionLabel(_ record: SessionRecord) -> String? {
        guard let run = runs[record.id] else { return "Open Shell" }
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running: return run.panes.count > 1 ? "Restart Pane" : "Restart Shell"
            case .stopping: return nil
            case .failed: return "Open Shell"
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
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running:
                pane.restartRequested = true
                stopPanes([pane], in: run)
            case .failed: restartPane(pane, in: run)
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
            pane.state = .stopping
            pane.terminal.stop()
        }
        if hadAgents { refreshAgentOverview() }
        refresh(run.record)
    }

    private func refresh(_ record: SessionRecord, focus: Bool = false) {
        if let run = runs[record.id] { refreshAgentMetadata(in: run) }
        sidebar.refresh(record)
        if isSelected(record) { render(focus: focus) }
    }

    @discardableResult
    private func refreshAgentMetadata(in run: WorkspaceSession) -> Bool {
        guard run.refreshAgentMetadata() else { return false }
        if canSave {
            do { try store.save(document) }
            catch { NSLog("Termish couldn’t save the session agent metadata: %@", error.localizedDescription) }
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
            detail.terminalTabs.update(run.terminalTabs.map { .init(id: $0.id, title: $0.title) },
                                       selectedID: run.selectedTabID)
            detail.show(terminals: run.layout, focus: focus)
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
}

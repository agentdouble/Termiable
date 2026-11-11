import AppKit
import Darwin
import TerminalCore

private final class SessionRun {
    enum State {
        case running, stopping, failed

        var isActive: Bool { self == .running || self == .stopping }
    }

    let record: SessionRecord
    let project: WorkspaceProject
    let pane = TerminalPane()
    let restartedAfterExit: Bool
    var state = State.running
    var program: TerminalProgramStatus?
    var showsInAgentOverview: Bool { state == .running && program != nil }

    init(record: SessionRecord, project: WorkspaceProject, restartedAfterExit: Bool) {
        self.record = record
        self.project = project
        self.restartedAfterExit = restartedAfterExit
    }

}

final class WorkspaceController: NSSplitViewController {
    private let sidebar = ProjectSidebar()
    private let detail: WorkspaceDetail
    private let store = WorkspaceStore()
    private let settings: TermiaSettings
    private var document = WorkspaceDocument()
    private var runs: [UUID: SessionRun] = [:]
    private var canSave = true
    private var isShuttingDown = false
    private var activeTab: WorkspaceTab?
    private enum Composer { case newProject, existingFolder, newSpace }
    private var composer: Composer?

    init(settings: TermiaSettings) {
        self.settings = settings
        detail = WorkspaceDetail(settings: settings)
        super.init(nibName: nil, bundle: nil)
        settings.onProjectsRootChanged = { [weak self] in
            guard let self, composer == .newProject else { return }
            detail.updateHeading(self.settings.projectsRoot)
        }
    }

    required init?(coder: NSCoder) { nil }

    var hasActiveSessions: Bool { runs.values.contains { $0.state.isActive } }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.dividerStyle = .thin
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 220
        sidebarItem.maximumThickness = 380
        sidebarItem.preferredThicknessFraction = 0.27
        sidebarItem.canCollapse = false
        addSplitViewItem(sidebarItem)

        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 400
        addSplitViewItem(detailItem)

        sidebar.onAddProject = { [weak self] space in self?.addProject(in: space) }
        sidebar.onNewSpace = { [weak self] in self?.newSpace() }
        sidebar.onMoveProject = { [weak self] project, space in self?.moveProject(project, to: space) }
        sidebar.onNewSession = { [weak self] project in self?.newSession(in: project) }
        sidebar.onDeleteSession = { [weak self] record in self?.deleteSession(record) }
        sidebar.onSelection = { [weak self] _ in
            guard let self else { return }
            leaveTab(restoreSelection: false)
            composer = nil
            render(focus: true)
        }
        sidebar.onSettings = { [weak self] in self?.showSettings() }
        sidebar.onAgents = { [weak self] in self?.showAgents() }
        detail.agentOverview.onOpenSession = { [weak self] id in self?.openAgentSession(id) }
        sidebar.sessionActionLabel = { [weak self] record in self?.sessionActionLabel(record) }
        sidebar.onSessionAction = { [weak self] record in self?.performSessionAction(record) }
        sidebar.presentation = { [weak self] record in self?.presentation(for: record) }
    }

    func loadProjects() {
        do {
            document = try store.load()
            let initial = document.projects.first.map { $0 as AnyObject } ?? document.spaces.first
            sidebar.update(document, selecting: initial)
        } catch {
            canSave = false
            showError("Couldn’t open projects", error)
        }
        render()
    }

    func stopAll() {
        isShuttingDown = true
        for run in runs.values where run.state.isActive { run.pane.stop() }
    }

    func showAgents() {
        showTab(.agents)
    }

    private func refreshAgentOverview() {
        guard activeTab == .agents else { return }
        var entries: [AgentOverviewEntry] = []
        for project in document.projects {
            for record in project.sessions {
                guard let run = runs[record.id], run.showsInAgentOverview else { continue }
                entries.append(.init(id: record.id, title: "\(project.name) · \(record.displayTitle)",
                                     terminal: run.pane.view))
            }
        }
        detail.agentOverview.update(entries)
    }

    private func openAgentSession(_ id: UUID) {
        guard view.window?.attachedSheet == nil, let run = runs[id] else { return }
        leaveTab(restoreSelection: false)
        composer = nil
        sidebar.select(run.record, expanding: run.project)
        render(focus: true)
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

    private func createSpace(named name: String) {
        do {
            let space = try WorkspaceSpace(name: name)
            var updated = document
            updated.spaces.append(space)
            try store.save(updated)
            document = updated
            composer = nil
            sidebar.update(document, selecting: space)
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
        composer = .existingFolder
        detail.compose(title: "", prompt: "Attach a folder", placeholder: "~/Projects/my-project",
                       fieldLabel: "Project folder path", button: "Add Project",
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
        sidebar.update(document, selecting: project, expanding: project)
        render()
    }

    private func moveProject(_ project: WorkspaceProject, to space: WorkspaceSpace?) {
        guard canSave, view.window?.attachedSheet == nil, project.spaceID != space?.id else { return }
        do {
            try assign(project, to: space)
            sidebar.update(document, selecting: sidebar.selection as AnyObject?, expanding: project)
        } catch {
            showError("Couldn’t move project", error)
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

    private func cancelComposer() {
        composer = nil
        render(focus: true)
    }

    func newSession() {
        guard view.window?.attachedSheet == nil else { return }
        leaveTab()
        if let project = sidebar.selection as? WorkspaceProject {
            newSession(in: project)
        } else if let record = sidebar.selection as? SessionRecord, let project = project(containing: record) {
            newSession(in: project)
        } else if let space = sidebar.selection as? WorkspaceSpace {
            let projects = document.projects.filter { $0.spaceID == space.id }
            if projects.count == 1, let project = projects.first { newSession(in: project) }
            else if projects.isEmpty { addProject(in: space) }
        } else if document.projects.count == 1, let project = document.projects.first {
            newSession(in: project)
        } else if document.projects.isEmpty {
            addProject()
        }
    }

    private func newSession(in project: WorkspaceProject) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        let record = SessionRecord(title: defaultTitle(in: project))
        project.sessions.append(record)
        do {
            try store.save(document)
        } catch {
            project.sessions.removeLast()
            showError("Couldn’t save session", error)
            return
        }
        composer = nil
        sidebar.update(document, selecting: record, expanding: project)
        render(focus: true)
    }

    private func deleteSession(_ record: SessionRecord) {
        guard canSave, let project = project(containing: record),
              let index = project.sessions.firstIndex(where: { $0.id == record.id }) else { return }
        let wasSelected = isSelected(record)
        let previousSelection = sidebar.selection as AnyObject?
        project.sessions.remove(at: index)
        do {
            try store.save(document)
        } catch {
            project.sessions.insert(record, at: index)
            showError("Couldn’t delete session", error)
            return
        }

        let run = runs.removeValue(forKey: record.id)
        if let run {
            run.pane.onExit = nil
            run.pane.stop()
        }
        let selection: AnyObject?
        if wasSelected {
            selection = project.sessions.isEmpty ? project : project.sessions[min(index, project.sessions.count - 1)]
        } else {
            selection = previousSelection
        }
        sidebar.update(document, selecting: selection)
        detail.agentOverview.forgetHiddenSession(record.id)
        if run?.showsInAgentOverview == true { refreshAgentOverview() }
        render(focus: wasSelected)
    }

    private func defaultTitle(in project: WorkspaceProject) -> String {
        let titles = Set(project.sessions.map(\.title))
        if !titles.contains("Terminal") { return "Terminal" }
        var index = 2
        while titles.contains("Terminal \(index)") { index += 1 }
        return "Terminal \(index)"
    }

    private func launch(_ record: SessionRecord, in project: WorkspaceProject, restartedAfterExit: Bool = false) {
        guard !isShuttingDown, runs[record.id]?.state.isActive != true else { return }
        let run = SessionRun(record: record, project: project, restartedAfterExit: restartedAfterExit)
        runs[record.id] = run
        run.pane.onProgramUpdate = { [weak self, weak run] program, title in
            guard let self, let run else { return }
            updateProgram(program, title: title, for: run)
        }
        run.pane.onExit = { [weak self, weak run] status in
            guard let self, let run else { return }
            shellExited(run, status: status)
        }
        refresh(record, focus: true)

        do {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: project.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw CocoaError(.fileNoSuchFile) }
            try run.pane.launch(shell: TerminalPane.loginShell, directory: project.path)
        } catch {
            run.state = .failed
            run.pane.showMessage("Couldn’t open a shell: \(error.localizedDescription)")
            refresh(record)
        }
    }

    private func updateProgram(_ program: TerminalProgramStatus?, title: String?, for run: SessionRun) {
        guard run.state == .running else { return }
        let wasAgent = run.showsInAgentOverview
        let statusChanged = run.program != program
        run.program = program
        let titleChanged = title.map { updateConversationTitle($0, for: run) } ?? false
        if statusChanged || titleChanged { sidebar.refresh(run.record) }
        if wasAgent != run.showsInAgentOverview {
            refreshAgentOverview()
        } else if titleChanged, activeTab == .agents {
            detail.agentOverview.updateTitle("\(run.project.name) · \(run.record.displayTitle)", for: run.record.id)
        }
    }

    private func updateConversationTitle(_ title: String, for run: SessionRun) -> Bool {
        let conversation: String?
        switch run.program?.application {
        case "codex": conversation = CodexTerminalTitle.conversation(in: title, project: run.project.name)
        case "claude": conversation = ClaudeCodeIntegration.conversation(in: title)
        default: conversation = nil
        }
        guard let conversation, run.record.conversationTitle != conversation else { return false }
        run.record.conversationTitle = conversation
        if canSave {
            do { try store.save(document) }
            catch { NSLog("Termia couldn’t save the session title: %@", error.localizedDescription) }
        }
        return true
    }

    private func shellExited(_ run: SessionRun, status: Int32) {
        let record = run.record
        guard runs[record.id] === run else { return }
        let stopped = run.state == .stopping
        runs.removeValue(forKey: record.id)
        if run.showsInAgentOverview { refreshAgentOverview() }

        if !isShuttingDown, composer == nil, isSelected(record) {
            if stopped || !run.restartedAfterExit || run.pane.hasUserInput {
                launch(record, in: run.project, restartedAfterExit: !stopped)
                return
            }
            run.state = .failed
            runs[record.id] = run
            run.pane.showMessage("Shell exited again before receiving input (\(ProcessExit.description(status))). Choose Open Shell from the session menu to retry.")
        }
        refresh(record)
    }

    private func sessionActionLabel(_ record: SessionRecord) -> String? {
        switch runs[record.id]?.state {
        case .running: return isSelected(record) && composer == nil ? "Restart Shell" : "Stop Shell"
        case .stopping: return nil
        default: return "Open Shell"
        }
    }

    private func performSessionAction(_ record: SessionRecord) {
        if runs[record.id]?.state == .running {
            stop(record)
        } else if let project = project(containing: record) {
            launch(record, in: project)
        }
    }

    private func stop(_ record: SessionRecord) {
        guard let run = runs[record.id], run.state == .running else { return }
        let wasAgent = run.showsInAgentOverview
        run.state = .stopping
        run.pane.stop()
        if wasAgent { refreshAgentOverview() }
        refresh(record)
    }

    private func refresh(_ record: SessionRecord, focus: Bool = false) {
        sidebar.refresh(record)
        if isSelected(record) { render(focus: focus) }
    }

    private func isSelected(_ record: SessionRecord) -> Bool {
        (sidebar.selection as? SessionRecord)?.id == record.id
    }

    private func project(containing record: SessionRecord) -> WorkspaceProject? {
        document.projects.first { project in project.sessions.contains { $0.id == record.id } }
    }

    private func presentation(for record: SessionRecord) -> SessionPresentation? {
        guard let run = runs[record.id], run.state == .running, let program = run.program else { return nil }
        let name = agentName(program.application)
        switch program.state {
        case .working:
            return .init(label: "\(name) is working", symbol: "", color: WorkspaceTheme.accent, animates: true)
        case .blocked:
            return .init(label: "\(name) is waiting for input", symbol: "questionmark", color: .systemOrange)
        case .done:
            return .init(label: "\(name) finished the response", symbol: "questionmark", color: .systemOrange)
        default:
            return nil
        }
    }

    private func agentName(_ application: String) -> String {
        switch application {
        case "codex": return "Codex"
        case "claude": return "Claude Code"
        default: return application
        }
    }

    private func render(focus: Bool = false) {
        guard composer == nil, activeTab == nil else { return }
        if let record = sidebar.selection as? SessionRecord, let project = project(containing: record) {
            guard let run = runs[record.id] else {
                launch(record, in: project)
                return
            }
            detail.show(terminal: run.pane.view, focus: focus)
        } else if let project = sidebar.selection as? WorkspaceProject {
            detail.show(placeholder: project.sessions.isEmpty ? "No sessions yet" : "Select a session",
                        button: "New Session", perform: { [weak self] in self?.newSession(in: project) })
        } else if let space = sidebar.selection as? WorkspaceSpace {
            detail.show(placeholder: space.name, button: "Add Project",
                        perform: { [weak self] in self?.addProject(in: space) })
        } else {
            detail.show(title: "", placeholder: canSave ? "Add a project to get started" : "Projects unavailable",
                        button: canSave ? "Add Project" : nil, perform: { [weak self] in self?.addProject() })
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

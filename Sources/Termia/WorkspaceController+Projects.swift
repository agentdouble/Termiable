import AppKit
import Darwin

extension WorkspaceController {
    func newSpace(on connection: SSHConnection? = nil) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        composer = .newSpace
        composerConnection = connection
        detail.compose(title: connection.map { "\($0.name) · \($0.destination)" } ?? "",
                       prompt: "Nouvel espace", placeholder: "Nom de l’espace",
                       fieldLabel: "Nom de l’espace", button: "Créer l’espace",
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
        promptForName(title: "Renommer le projet", name: project.name) { [weak self] name in
            guard let self else { return }
            let previous = project.displayName
            project.displayName = name
            do { try store.save(document) }
            catch { project.displayName = previous; throw error }
        }
    }

    func renameSpace(_ space: WorkspaceSpace) {
        promptForName(title: "Renommer l’espace", name: space.name) { [weak self] name in
            guard let self else { return }
            let previous = space.name
            space.name = name
            do { try store.save(document) }
            catch { space.name = previous; throw error }
        }
    }

    func confirmSpaceRemoval(_ space: WorkspaceSpace) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Retirer « \(space.name) » de \(AppIdentity.displayName) ?"
        if let machine = document.connection(withID: space.connectionID) {
            alert.informativeText = "Ses projets et ses sessions resteront sous \(machine.name)."
        } else {
            alert.informativeText = "Ses projets et ses sessions resteront dans la barre latérale."
        }
        let remove = alert.addButton(withTitle: "Retirer l’espace")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addCancelButton()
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
            showError("L’espace n’a pas pu être retiré", error)
            return
        }
        let selected = sidebar.selection as AnyObject?
        let removesSelection = selected === space
        let fallback: AnyObject? = document.activeProjects.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(space.connectionID) }).map { $0 as AnyObject }
            ?? document.spaces.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(space.connectionID) })
            ?? space.connectionID.flatMap { sidebar.machineNode(for: $0) }
        updateSidebar(selecting: removesSelection ? fallback : selected)
        render(focus: removesSelection)
    }

    func promptForName(title: String, name: String, save: @escaping (String) throws -> Void) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Renommer")
        alert.addCancelButton()
        let field = NSTextField(string: name)
        field.font = WorkspaceTheme.ui(13)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        field.setAccessibilityLabel("Nom")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try save(WorkspaceName.validated(field.stringValue))
                updateSidebar(selecting: sidebar.selection as AnyObject?)
                render()
            } catch { showError("Le nom n’a pas pu être modifié", error) }
        }
        field.selectText(nil)
    }

    func createSpace(named name: String) {
        guard canSave else { return }
        if let targetConnection = composerConnection, document.connection(withID: targetConnection.id) == nil {
            showError("L’espace n’a pas pu être créé", RemoteFailure("La connexion SSH sélectionnée n’existe plus."))
            return
        }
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
            showError("L’espace n’a pas pu être créé", error)
        }
    }

    func addProject(in space: WorkspaceSpace? = nil, on connection: SSHConnection? = nil) {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil else { return }
        let initialConnection = connection ?? document.connection(withID: space?.connectionID)
        composerConnection = space != nil ? document.connection(withID: space?.connectionID) : initialConnection
        if view.window != nil {
            presentQuickNewProjectSheet(in: space, on: composerConnection, enableInCTO: false)
            return
        }
        leaveTab()
        composer = .newProject
        let lockedToSpaceMachine = space != nil
        let initialHeading: String
        if let conn = composerConnection {
            initialHeading = lockedToSpaceMachine ? "\(conn.name) · \(conn.projectsRoot)" : conn.projectsRoot
        } else {
            initialHeading = settings.projectsRoot
        }
        detail.compose(title: initialHeading, prompt: "Nouveau projet", placeholder: "Nom du projet",
                       fieldLabel: "Nom du projet", button: "Créer le projet",
                       submit: { [weak self] in self?.createProject(named: $0, in: space) },
                       cancel: { [weak self] in self?.cancelComposer() },
                       browseTitle: "Dossier existant", browse: { [weak self] in
                           self?.attachProject(in: space, on: self?.composerConnection)
                       },
                       connections: lockedToSpaceMachine ? nil : document.connections,
                       selectedConnection: composerConnection,
                       onMachine: { [weak self] connection in
                           self?.composerConnection = connection
                           self?.detail.updateHeading(connection?.projectsRoot ?? self?.settings.projectsRoot ?? "")
                       })
    }

    func presentQuickNewProjectSheet(
        in space: WorkspaceSpace? = nil,
        on connection: SSHConnection? = nil,
        enableInCTO: Bool = false
    ) {
        guard canSave, !isShuttingDown, let window = view.window, window.attachedSheet == nil else { return }
        let resolvedConnection = space != nil ? document.connection(withID: space?.connectionID) : connection
        let lockedToSpaceMachine = space != nil
        let sheet = QuickNewProjectSheet(
            initialParentPath: settings.lastProjectParentDirectory,
            connections: document.connections,
            selectedConnection: resolvedConnection,
            allowsMachineSelection: !lockedToSpaceMachine
        )
        quickNewProjectSheet = sheet
        sheet.onCreate = { [weak self] request in
            self?.createBlankProject(from: request, in: space, enableInCTO: enableInCTO)
        }
        sheet.onClose = { [weak self] in
            self?.quickNewProjectSheet = nil
        }
        sheet.present(on: window)
    }

    func createBlankProject(
        from request: QuickNewProjectSheet.Request,
        in space: WorkspaceSpace?,
        enableInCTO: Bool
    ) {
        guard canSave, !isShuttingDown else { return }
        if let connection = request.connection {
            let spaceID = space?.id
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.createFolder(connection, name: request.name) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, canSave, !isShuttingDown, view.window?.attachedSheet == nil,
                          document.connections.contains(connection) else { return }
                    let validSpace = spaceID.flatMap { self.document.space(withID: $0) }
                    do {
                        try registerProject(
                            path: result.get(),
                            in: validSpace,
                            connection: connection,
                            enableInCTO: enableInCTO
                        )
                    } catch {
                        showError("Le projet n’a pas pu être créé", error)
                    }
                }
            }
            return
        }
        do {
            try createBlankLocalProject(
                named: request.name,
                under: request.localParentPath,
                in: space,
                enableInCTO: enableInCTO
            )
        } catch {
            showError("Le projet n’a pas pu être créé", error)
        }
    }

    @discardableResult
    func createBlankLocalProject(
        named name: String,
        under parentPath: String,
        in space: WorkspaceSpace? = nil,
        enableInCTO: Bool = false
    ) throws -> WorkspaceProject {
        let folder = try ProjectDirectories.create(named: name, under: parentPath)
        do {
            let project = try registerProject(folder, in: space, enableInCTO: enableInCTO)
            settings.lastProjectParentDirectory = QuickNewProjectValidator.abbreviateLocalParent(parentPath)
            return project
        } catch {
            _ = rmdir(folder.path)
            throw error
        }
    }

    func createProject(named name: String, in space: WorkspaceSpace?) {
        quickNewProjectSheet?.dismiss()
        if let connection = composerConnection {
            let spaceID = space?.id
            remoteQueue.async { [weak self] in
                let result = Result { try RemoteExecution.createFolder(connection, name: name) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, canSave, !isShuttingDown, view.window?.attachedSheet == nil,
                          document.connections.contains(connection) else { return }
                    let validSpace = spaceID.flatMap { self.document.space(withID: $0) }
                    do { try registerProject(path: result.get(), in: validSpace, connection: connection) }
                    catch { showError("Le projet n’a pas pu être créé", error) }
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
            showError("Le projet n’a pas pu être créé", error)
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
        detail.compose(title: initialHeading, prompt: "Ajouter un dossier",
                       placeholder: composerConnection?.projectsRoot ?? "/Users/vous/Projets/mon-projet",
                       fieldLabel: "Chemin du dossier", button: "Ajouter le projet", preferredFieldWidth: 520,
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
                do { try self?.registerProject(path: path, in: space, connection: connection) }
                catch { self?.showError("Le projet n’a pas pu être ajouté", error) }
            }
            picker.onClose = { [weak self] in self?.remoteFolderPicker = nil }
            picker.present(on: window)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Ajouter le projet"
        panel.prompt = "Ajouter"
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
                    do { try registerProject(path: result.get(), in: validSpace, connection: connection) }
                    catch { showError("Le projet n’a pas pu être ajouté", error) }
                }
            }
            return
        }
        do { try registerProject(ProjectDirectories.existing(input.trimmingCharacters(in: .whitespacesAndNewlines)), in: space) }
        catch { showError("Le projet n’a pas pu être ajouté", error) }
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
                    try registerProject(path: result.get(),
                                        in: document.space(withID: spaceID), connection: connection, moveExisting: false)
                } catch { showError("Le projet n’a pas pu être créé", error) }
            }
        }
    }

    func createProject(from terminal: TerminalPane, in space: WorkspaceSpace? = nil) {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil else { return }
        do {
            guard let path = terminal.workingDirectory else { throw ProjectDirectories.Failure.terminalDirectoryUnavailable }
            try registerProject(ProjectDirectories.existing(path), in: space, moveExisting: false)
        } catch { showError("Le projet n’a pas pu être créé", error) }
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
            showError("Le dossier n’a pas pu être ouvert dans le Finder", error)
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
                         moveExisting: Bool = true, enableInCTO: Bool = false,
                         keepCurrentTab: Bool = false) throws -> WorkspaceProject {
        try registerProject(path: url.path, in: space, connection: connection,
                            moveExisting: moveExisting, enableInCTO: enableInCTO,
                            keepCurrentTab: keepCurrentTab)
    }

    @discardableResult
    func registerProject(path rawPath: String, in space: WorkspaceSpace?, connection: SSHConnection? = nil,
                         moveExisting: Bool = true, enableInCTO: Bool = false,
                         keepCurrentTab: Bool = false) throws -> WorkspaceProject {
        guard !archiveIsMoving(rawPath, connectionID: connection?.id) else {
            throw RemoteFailure("Attendez la fin de l’archivage de ce worktree.")
        }
        let path = connection == nil
            ? URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
            : rawPath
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
        if enableInCTO {
            addCTOFolder(at: project.path, on: connection)
            updateSidebar(selecting: sidebar.selection as AnyObject?)
            refreshCTOSidebar()
            if connection != nil { refreshRemoteSessions(project) }
            return project
        }
        if keepCurrentTab {
            updateSidebar(selecting: sidebar.selection as AnyObject?)
            refreshCTOSidebar()
            if connection != nil { refreshRemoteSessions(project) }
            return project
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
            showError("Le projet n’a pas pu être archivé", RemoteFailure("Attendez que le terminal isolé soit ouvert."))
            return
        }
        let previousArchive = project.archivedAt
        let previousSession = document.selectedSessionID
        let previousCTO = document.cto
        let archivedTarget = document.ctoTarget(for: project)
        project.archivedAt = archived ? Date() : nil
        if archived {
            document.cto?.removeProject(project, connectionName: archivedTarget.connectionName)
            if project.sessions.contains(where: { $0.id == previousSession }) { document.selectedSessionID = nil }
        }
        do { try store.save(document) }
        catch {
            project.archivedAt = previousArchive
            document.selectedSessionID = previousSession
            document.cto = previousCTO
            showError(archived ? "Le projet n’a pas pu être archivé" : "Le projet n’a pas pu être restauré", error)
            return
        }
        if archived {
            if let ctoID = document.cto?.conversation.id, let liveCTO = chatableViews[ctoID] {
                liveCTO.removeCTOTargets { $0.id == project.id || $0.isSameFolder(as: archivedTarget) }
            }
            saveCTOState()
            let selected = sidebar.selection as AnyObject?
            let selectionIsArchived = selected === project || project.sessions.contains { $0 === selected }
            let fallback = document.space(withID: project.spaceID) as AnyObject?
                ?? document.activeProjects.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(project.connectionID) })
                ?? project.connectionID.flatMap { sidebar.machineNode(for: $0) }
            if selectionIsArchived { composer = nil }
            updateSidebar(selecting: selectionIsArchived ? fallback : selected)
            render()
        } else if isShowingCTO {
            updateSidebar(selecting: sidebar.selection as AnyObject?)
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
            render(focus: false)
            return true
        } catch {
            showError("L’élément n’a pas pu être déplacé", error)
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
        alert.messageText = "Retirer « \(project.name) » de \(AppIdentity.displayName) ?"
        alert.informativeText = project.sessions.isEmpty
            ? "Son dossier et ses fichiers resteront sur le disque."
            : "\(AppIdentity.displayName) fermera ses sessions et archivera leurs worktrees isolés. Le dossier du projet et ses fichiers resteront sur le disque."
        let remove = alert.addButton(withTitle: "Retirer le projet")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addCancelButton()
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeProject(project) }
        }
    }

    func removeProject(_ project: WorkspaceProject, remoteStopped: Bool = false, detachedOffline: Bool = false) {
        if !remoteStopped, endRemoteSessions(project.sessions, in: project, then: { [weak self] offline in
            self?.removeProject(project, remoteStopped: true, detachedOffline: offline)
        }) { return }
        guard let index = document.projects.firstIndex(where: { $0 === project }) else { return }
        let removedTarget = document.ctoTarget(for: project)
        var updated = document
        updated.projects.remove(at: index)
        updated.cto?.removeProject(project, connectionName: removedTarget.connectionName)
        if let selectedID = updated.selectedSessionID, project.sessions.contains(where: { $0.id == selectedID }) {
            updated.selectedSessionID = nil
        }
        if !detachedOffline {
            retainWorktreeArchives(project.sessions, project: project, in: &updated)
        }
        do {
            try store.save(updated)
        } catch {
            showError("Le projet n’a pas pu être retiré", error)
            return
        }

        let previousSelection = sidebar.selection
        let selectedSession = previousSelection as? SessionRecord
        let removesSelection = (previousSelection as? WorkspaceProject) === project
            || project.sessions.contains { $0 === selectedSession }
        let selection: AnyObject?
        if removesSelection {
            selection = updated.space(withID: project.spaceID).map { $0 as AnyObject }
                ?? updated.activeProjects.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(project.connectionID) }).map { $0 as AnyObject }
                ?? project.connectionID.flatMap { sidebar.machineNode(for: $0) }
        } else {
            selection = previousSelection as AnyObject?
        }

        document = updated
        if let ctoID = document.cto?.conversation.id, let liveCTO = chatableViews[ctoID] {
            liveCTO.removeCTOTargets { $0.id == project.id || $0.isSameFolder(as: removedTarget) }
        }
        saveCTOState()
        for record in project.sessions {
            if detachedOffline {
                detachSessionForRemovedConnection(record)
            } else {
                discardSession(record)
            }
        }
        if !detachedOffline {
            refreshWorktreeArchives(for: project.sessions)
        }
        updateSidebar(selecting: selection)
        render(focus: removesSelection)
    }

    func cancelComposer() {
        quickNewProjectSheet?.dismiss()
        composer = nil
        render(focus: true)
    }
}

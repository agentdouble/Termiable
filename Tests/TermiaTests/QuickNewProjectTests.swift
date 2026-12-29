import AppKit
import AppUI
import RemoteSSH
import XCTest
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

final class QuickNewProjectTests: XCTestCase {
    private var folder: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("quick-new-project-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("projects/existing"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("custom-parent"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ relative: String) -> String {
        folder.appendingPathComponent(relative).path
    }

    private var store: WorkspaceStore {
        WorkspaceStore(url: folder.appendingPathComponent("data/workspace.json"))
    }

    @MainActor
    private func makeController(_ document: WorkspaceDocument? = nil) throws -> (WorkspaceController, TermiaSettings) {
        _ = NSApplication.shared
        if let document { try store.save(document) }
        let suite = "Mimpli.QuickNewProjectTests.\(UUID())"
        suites.append(suite)
        let settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(path("projects"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view
        controller.loadProjects()
        return (controller, settings)
    }

    // MARK: Validation

    func testValidatorRejectsEmptyInvalidExistingAndComputesPreview() throws {
        let projectsRoot = path("projects")

        XCTAssertEqual(
            QuickNewProjectValidator.validate(name: "   ", parentPath: projectsRoot, connection: nil),
            .empty
        )

        for bad in [".", "..", "nested/name", "bad\u{0007}name"] {
            let result = QuickNewProjectValidator.validate(name: bad, parentPath: projectsRoot, connection: nil)
            if case .invalidName = result {} else {
                XCTFail("Expected .invalidName for \(bad), got \(result)")
            }
        }

        // Parent pointing to a regular file is rejected.
        let fileURL = folder.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: fileURL)
        if case .invalidParent = QuickNewProjectValidator.validate(name: "demo", parentPath: fileURL.path, connection: nil) {} else {
            XCTFail("Expected .invalidParent when parent is a regular file")
        }

        // Existing folder is rejected.
        if case .alreadyExists = QuickNewProjectValidator.validate(name: "existing", parentPath: projectsRoot, connection: nil) {} else {
            XCTFail("Expected .alreadyExists for existing directory")
        }

        // Valid local folder produces full path and preview.
        let valid = QuickNewProjectValidator.validate(name: "  mon-projet  ", parentPath: projectsRoot, connection: nil)
        let expectedPath = URL(fileURLWithPath: projectsRoot).appendingPathComponent("mon-projet").path
        XCTAssertEqual(
            valid,
            .valid(fullPath: expectedPath, displayPath: (expectedPath as NSString).abbreviatingWithTildeInPath)
        )
        XCTAssertEqual(
            QuickNewProjectValidator.previewPath(name: "", parentPath: projectsRoot, connection: nil),
            "\((projectsRoot as NSString).abbreviatingWithTildeInPath)/…"
        )

        // Remote POSIX and Windows paths.
        let posixRemote = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv/projets")
        XCTAssertEqual(
            QuickNewProjectValidator.validate(name: "api", parentPath: projectsRoot, connection: posixRemote),
            .valid(fullPath: "/srv/projets/api", displayPath: "/srv/projets/api")
        )
        let winRemote = SSHConnection(name: "win", host: "win.invalid", projectsRoot: #"C:\Projects"#)
        XCTAssertEqual(
            QuickNewProjectValidator.validate(name: "game", parentPath: projectsRoot, connection: winRemote),
            .valid(fullPath: #"C:\Projects\game"#, displayPath: #"C:\Projects\game"#)
        )
        if case .invalidName = QuickNewProjectValidator.validate(name: "bad:name", parentPath: projectsRoot, connection: winRemote) {} else {
            XCTFail("Expected .invalidName for colon in Windows remote project name")
        }
    }

    // MARK: Creation & Persistence

    @MainActor
    func testCreateBlankLocalProjectCreatesDirectoryPersistsWorkspaceAndRemembersParent() throws {
        let (controller, settings) = try makeController()
        defer { controller.stopAll() }

        let customParent = path("custom-parent")
        let project = try controller.createBlankLocalProject(
            named: "nouveau-service",
            under: customParent,
            in: nil,
            enableInCTO: false
        )

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertEqual(project.name, "nouveau-service")
        XCTAssertTrue(controller.document.projects.contains { $0.id == project.id })

        let persisted = try store.load()
        XCTAssertEqual(persisted.projects.map(\.path), [project.path])
        XCTAssertEqual(
            settings.lastProjectParentDirectory,
            QuickNewProjectValidator.abbreviateLocalParent(customParent)
        )

        // Creating the same blank project again fails with alreadyExists.
        XCTAssertThrowsError(
            try controller.createBlankLocalProject(named: "nouveau-service", under: customParent, in: nil, enableInCTO: false)
        )
    }

    // MARK: CTO Integration

    @MainActor
    func testCTOSidebarAddMenuAndAutoEnableNewBlankProjectInCTOScope() throws {
        let (controller, _) = try makeController()
        controller.openCTO()
        XCTAssertTrue(controller.isShowingCTO)

        let sidebar = controller.detail.cto.sidebar
        let menu = sidebar.addMenu(for: nil)
        XCTAssertEqual(menu.items.map(\.title), ["Nouveau projet vierge…", "Ajouter un dossier existant…"])

        var triggeredCreate = false
        var triggeredBrowse = false
        let originalCreate = sidebar.onCreateBlankProject
        let originalBrowse = sidebar.onAddFolder
        sidebar.onCreateBlankProject = { _ in triggeredCreate = true }
        sidebar.onAddFolder = { _ in triggeredBrowse = true }
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menu.items[0].action), to: menu.items[0].target, from: menu.items[0]))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menu.items[1].action), to: menu.items[1].target, from: menu.items[1]))
        XCTAssertTrue(triggeredCreate)
        XCTAssertTrue(triggeredBrowse)
        sidebar.onCreateBlankProject = originalCreate
        sidebar.onAddFolder = originalBrowse

        let project = try controller.createBlankLocalProject(
            named: "cto-app",
            under: path("projects"),
            in: nil,
            enableInCTO: true
        )

        // User stays on CTO view, project exists on disk, is persisted, and is auto-enabled in CTO scope.
        XCTAssertTrue(controller.isShowingCTO)
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path))
        XCTAssertEqual(try store.load().projects.map(\.path), [project.path])

        let button = try XCTUnwrap(sidebar.projectButtons.first { $0.title == "cto-app" })
        XCTAssertTrue(button.isOn, "New blank project created from CTO must be checked automatically")
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertTrue(chat.ctoManager?.targets.contains { $0.directory == project.path } == true)
        controller.stopAll()

        // Relaunch confirms both workspace.json and CTO scope persisted.
        let (reloaded, _) = try makeController()
        defer { reloaded.stopAll() }
        reloaded.openCTO()
        let reloadedButton = try XCTUnwrap(reloaded.detail.cto.sidebar.projectButtons.first { $0.title == "cto-app" })
        XCTAssertTrue(reloadedButton.isOn)
    }

    // MARK: Sheet Interaction

    @MainActor
    func testQuickNewProjectSheetValidatesAndSubmitsOnEnter() throws {
        _ = NSApplication.shared
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let sheet = QuickNewProjectSheet(
            initialParentPath: path("projects"),
            connections: [radis],
            selectedConnection: nil,
            allowsMachineSelection: true
        )

        XCTAssertFalse(sheet.createButton.isEnabled)
        XCTAssertFalse(sheet.browseButton.isHidden)

        sheet.setProjectName("existing")
        XCTAssertFalse(sheet.createButton.isEnabled)
        XCTAssertEqual(sheet.validation.errorMessage, "Un dossier portant ce nom existe déjà à cet emplacement.")

        var submitted: QuickNewProjectSheet.Request?
        sheet.onCreate = { submitted = $0 }
        sheet.setProjectName("fresh-project")
        XCTAssertTrue(sheet.createButton.isEnabled)
        XCTAssertTrue(sheet.previewLabel.stringValue.hasSuffix("/fresh-project"))

        // Pressing Enter submits immediately.
        sheet.submit()
        XCTAssertEqual(
            submitted,
            QuickNewProjectSheet.Request(name: "fresh-project", localParentPath: path("projects"), connection: nil)
        )

        // Switching to SSH hides local Browse button and updates path preview to remote root.
        sheet.selectConnection(radis)
        XCTAssertTrue(sheet.browseButton.isHidden)
        XCTAssertEqual(sheet.previewLabel.stringValue, "/srv/fresh-project")
    }

    // MARK: Visual Snapshots (Day & Night)

    @MainActor
    func testRenderQuickNewProjectSnapshots() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["QUICK_NEW_PROJECT_SNAPSHOT_DIR"] else {
            throw XCTSkip("Set QUICK_NEW_PROJECT_SNAPSHOT_DIR to render Day/Night snapshots.")
        }
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            WorkspaceTheme.refresh()
        }

        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv/projets")

        for mode in [InterfaceAppearance.day, .night] {
            let appearance = NSAppearance(named: mode == .day ? .aqua : .darkAqua)!
            NSApp.appearance = appearance
            WorkspaceTheme.refresh()
            let suffix = mode == .day ? "day" : "night"

            // 1. Sheet in valid ready-to-create state
            let sheet = QuickNewProjectSheet(
                initialParentPath: path("projects"),
                connections: [radis],
                selectedConnection: nil,
                allowsMachineSelection: true
            )
            sheet.window?.appearance = appearance
            sheet.setProjectName("mon-nouveau-projet")
            sheet.window?.contentView?.layoutSubtreeIfNeeded()
            try writePNG(of: try XCTUnwrap(sheet.window?.contentView), to: outURL.appendingPathComponent("quick-new-project-sheet-\(suffix).png"))

            // 2. Sheet in validation error state (already exists)
            sheet.setProjectName("existing")
            sheet.window?.contentView?.layoutSubtreeIfNeeded()
            try writePNG(of: try XCTUnwrap(sheet.window?.contentView), to: outURL.appendingPathComponent("quick-new-project-error-\(suffix).png"))

            // 3. CTO Sidebar + menu visual preview
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 260))
            container.appearance = appearance
            WorkspaceTheme.fill(container, color: WorkspaceTheme.sidebar)

            let sidebar = CTOSidebarView(frame: NSRect(x: 0, y: 0, width: 220, height: 260))
            sidebar.appearance = appearance
            let sections = [
                CTOProjectSection(
                    connectionID: nil,
                    title: "Ce Mac",
                    isAvailable: true,
                    rows: [
                        .init(target: CTOScopeTarget(directory: "/tmp/termia"), isEnabled: true, isProject: true),
                        .init(target: CTOScopeTarget(directory: "/tmp/formable"), isEnabled: false, isProject: true),
                    ]
                ),
                CTOProjectSection(
                    connectionID: radis.id,
                    title: "radis",
                    isAvailable: true,
                    rows: [
                        .init(target: CTOScopeTarget(directory: "/srv/projets/api", connectionID: radis.id, connectionName: "radis"), isEnabled: true, isProject: true),
                    ]
                ),
            ]
            sidebar.update(sections, archivedProjects: [], conversations: []) { id in
                id == nil ? WorkspaceTheme.muted : WorkspaceTheme.accent
            }
            container.addSubview(sidebar)
            sidebar.layoutSubtreeIfNeeded()

            // Render a visual card mimicking the native `+` menu anchored to Ce Mac's `+` button.
            let menu = sidebar.addMenu(for: nil)
            let menuCard = NSView(frame: NSRect(x: 112, y: 162, width: 196, height: 64))
            WorkspaceTheme.fill(menuCard, color: WorkspaceTheme.canvas)
            WorkspaceTheme.setBorder(menuCard, color: WorkspaceTheme.border)
            menuCard.layer?.borderWidth = 1
            menuCard.layer?.cornerRadius = 8
            for (idx, item) in menu.items.enumerated() {
                let rowY: CGFloat = idx == 0 ? 34 : 6
                let row = NSView(frame: NSRect(x: 6, y: rowY, width: 184, height: 24))
                if idx == 0 {
                    WorkspaceTheme.fill(row, color: WorkspaceTheme.accent)
                    row.layer?.cornerRadius = 5
                }
                let label = WorkspaceTheme.label(
                    item.title,
                    size: 12.5,
                    color: idx == 0 ? .white : WorkspaceTheme.text,
                    weight: idx == 0 ? .medium : .regular
                )
                label.frame = NSRect(x: 8, y: 4, width: 168, height: 16)
                row.addSubview(label)
                menuCard.addSubview(row)
            }
            container.addSubview(menuCard)
            container.layoutSubtreeIfNeeded()
            try writePNG(of: container, to: outURL.appendingPathComponent("cto-add-menu-\(suffix).png"))
        }
    }

    private func writePNG(of view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: bounds))
        view.cacheDisplay(in: bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}

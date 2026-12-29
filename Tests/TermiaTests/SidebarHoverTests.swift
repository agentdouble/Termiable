import AppKit
import XCTest
@testable import Termia

final class SidebarHoverTests: XCTestCase {
    func testRowsRevealOneCreationButtonAndOneOptionsButtonOnHoverWithoutMovingTheTitle() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/project", spaceID: space.id)
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        let event = try XCTUnwrap(NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, subtype: 0, data1: 0, data2: 0))
        for item in [space as AnyObject, project as AnyObject] {
            let row = try XCTUnwrap(sidebar.outline.view(atColumn: 0, row: sidebar.outline.row(forItem: item),
                                                         makeIfNecessary: true) as? NSTableCellView)
            row.setFrameSize(NSSize(width: 195, height: 29))
            row.layoutSubtreeIfNeeded()
            let buttons = row.subviews.compactMap { $0 as? NSButton }.sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(buttons.count, 2)
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 0 })
            XCTAssertTrue(buttons.last?.toolTip?.hasPrefix("Autres actions pour") == true, "options stay on the outer edge")
            let field = try XCTUnwrap(row.textField)
            let unhoveredFrame = field.frame
            XCTAssertEqual(field.alignmentRect(forFrame: unhoveredFrame).maxX, row.bounds.maxX - SidebarLayout.gutter, accuracy: 1)
            row.mouseEntered(with: event)
            row.layoutSubtreeIfNeeded()
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 1 })
            let hoveredFrame = field.frame
            XCTAssertEqual(hoveredFrame.minX, unhoveredFrame.minX, accuracy: 0.5)
            XCTAssertLessThanOrEqual(field.alignmentRect(forFrame: hoveredFrame).maxX, buttons.first!.frame.minX - SidebarLayout.titleGap + 0.5)
            row.mouseExited(with: event)
            row.layoutSubtreeIfNeeded()
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 0 })
            XCTAssertEqual(field.frame, unhoveredFrame)
        }
    }

    func testSessionOptionsHoldDeletionAndProjectOptionsHoldIsolatedSessions() throws {
        _ = NSApplication.shared
        let project = WorkspaceProject(path: "/tmp/project")
        let session = SessionRecord(title: "Terminal")
        project.sessions = [session]
        var document = WorkspaceDocument()
        document.projects = [project]
        let sidebar = ProjectSidebar()
        sidebar.canOpenSessionInFinder = { _ in true }
        var isPreparing = false
        sidebar.isPreparingWorktree = { _ in isPreparing }
        sidebar.update(document)

        XCTAssertEqual(sidebar.optionsMenu(for: session).items.map(\.title),
                       ["Ouvrir dans le Finder", "Supprimer la session…"])
        var deleted: SessionRecord?
        sidebar.onDeleteSession = { deleted = $0 }
        let delete = try XCTUnwrap(sidebar.optionsMenu(for: session).items.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(delete.action), to: delete.target, from: delete))
        XCTAssertTrue(deleted === session)

        XCTAssertEqual(sidebar.optionsMenu(for: project).items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Nouvelle session", "Nouvelle session isolée", "Renommer…", "Ouvrir dans le Finder",
                        "Archiver le projet", "Retirer le projet…"])
        isPreparing = true
        XCTAssertFalse(sidebar.optionsMenu(for: project).items[1].isEnabled)
        XCTAssertEqual(sidebar.creationMenu().items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Nouveau terminal", "Nouveau projet vierge…", "Ajouter un dossier existant…", "Nouvel espace…"])
    }

    func testFoldedProjectShowsAWaitingDotThenItsSessionCount() throws {
        _ = NSApplication.shared
        let project = WorkspaceProject(path: "/tmp/project")
        let first = SessionRecord(title: "A"), second = SessionRecord(title: "B")
        project.sessions = [first, second]
        var document = WorkspaceDocument()
        document.projects = [project]
        var waiting = true
        let sidebar = ProjectSidebar()
        sidebar.presentation = { record in
            waiting && record === second ? .init(label: "Codex attend une réponse", sign: .waiting) : nil
        }
        sidebar.update(document)
        func row(_ item: AnyObject) throws -> SidebarRow {
            try XCTUnwrap(sidebar.outline.view(atColumn: 0, row: sidebar.outline.row(forItem: item),
                                               makeIfNecessary: true) as? SidebarRow)
        }
        XCTAssertEqual(try row(second).signView.sign, .waiting)
        XCTAssertEqual(try row(project).signView.sign, .none, "an open project lets its sessions speak")
        XCTAssertTrue(try row(project).countLabel.isHidden)

        sidebar.outline.collapseItem(project)
        XCTAssertEqual(try row(project).signView.sign, .waiting)
        XCTAssertTrue(try row(project).countLabel.isHidden)

        waiting = false
        sidebar.refresh(second)
        XCTAssertEqual(try row(project).signView.sign, .none)
        XCTAssertEqual(try row(project).countLabel.stringValue, "2")

        var preferences = SidebarPreferences()
        preferences.countsCollapsedSessions = false
        preferences.isCompact = true
        sidebar.apply(preferences)
        XCTAssertTrue(try row(project).countLabel.isHidden)
        XCTAssertEqual(sidebar.outline.rowHeight, 24)
    }
}

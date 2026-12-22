import AppKit
import XCTest
@testable import Termia

final class WorktreeArchiveControllerTests: XCTestCase {
    @MainActor func testTrashArchivesTheWorktreeAndSettingsCanEmptyItWithoutTouchingTheProject() async throws {
        _ = NSApplication.shared
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let (entry, original) = try fixture.worktree()
        let record = SessionRecord(id: entry.id, title: "Isolated", workspace: entry.workspace)
        let project = WorkspaceProject(path: fixture.source.path)
        project.sessions = [record]
        let store = WorkspaceStore(url: fixture.root.appendingPathComponent("workspace.json"))
        var document = WorkspaceDocument(); document.projects = [project]
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view; controller.loadProjects()
        defer { controller.stopAll() }
        let loaded = controller.document.projects[0].sessions[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer { window.close() }
        let delete = try XCTUnwrap(controller.sidebar.optionsMenu(for: loaded).items.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(delete.action), to: delete.target, from: delete))
        XCTAssertEqual(controller.document.projects[0].sessions.count, 1, "nothing is deleted before the confirmation")
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        for _ in 0..<100 where !controller.document.projects[0].sessions.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(controller.document.projects[0].sessions.isEmpty)
        XCTAssertEqual(try store.load().archivedWorktrees.count, 1)
        let infos: [WorktreeArchiveInfo] = await withCheckedContinuation { continuation in
            controller.refreshWorktreeArchives { continuation.resume(returning: $0) }
        }
        let info = try XCTUnwrap(infos.first)
        XCTAssertNil(info.issue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: info.path))
        let error: String? = await withCheckedContinuation { continuation in
            controller.emptyWorktreeArchives([entry.id]) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(error)
        XCTAssertTrue(try store.load().archivedWorktrees.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: info.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("tracked").path))
    }

    @MainActor func testProjectRemovalArchivesItsWorktreesAndFailedSaveLeavesThemRegisteredAndUnmoved() async throws {
        _ = NSApplication.shared
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let (entry, original) = try fixture.worktree()
        let project = WorkspaceProject(path: fixture.source.path)
        project.sessions = [SessionRecord(id: entry.id, title: "Isolated", workspace: entry.workspace)]
        let store = WorkspaceStore(url: fixture.root.appendingPathComponent("workspace.json"))
        var document = WorkspaceDocument(); document.projects = [project]
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view; controller.loadProjects()
        defer { controller.stopAll() }
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        do {
            _ = try await controller.performControl("mimpli_remove", arguments: ["kind": "project", "id": project.id.uuidString])
            XCTFail("A failed workspace save must leave the project and worktree untouched")
        } catch {
            XCTAssertEqual(controller.document.projects.count, 1)
            XCTAssertTrue(controller.document.archivedWorktrees.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        }
        try FileManager.default.removeItem(at: store.url)
        _ = try await controller.performControl("mimpli_remove", arguments: ["kind": "project", "id": project.id.uuidString])
        let saved = try store.load()
        XCTAssertTrue(saved.projects.isEmpty)
        XCTAssertEqual(saved.archivedWorktrees.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.destination(under: controller.worktreeArchive.root).path))
    }

    @MainActor func testEmptyArchivesRequiresConfirmationAndCancelHasNoEffect() async throws {
        _ = NSApplication.shared
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let entry = try fixture.worktree().0
        let archives = WorktreeArchivesView()
        archives.onRefresh = { done in
            done([WorktreeArchiveInfo(entry: entry, path: entry.workspace.rootPath, bytes: 4096, hasChanges: true, canRemove: true)])
        }
        var emptied = false
        archives.onEmpty = { _, done in emptied = true; done(nil) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSViewController(); content.view = archives; window.contentViewController = content
        window.setContentSize(NSSize(width: 400, height: 360))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        archives.refresh(); window.layoutIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let empty = try XCTUnwrap(descendants(archives).compactMap { $0 as? NSButton }.first { $0.title == "Vider…" })
        empty.performClick(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.alphaValue = 0
        sheet.hasShadow = false
        let copy = descendants(try XCTUnwrap(sheet.contentView)).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        XCTAssertTrue(copy.contains("non validés"))
        XCTAssertTrue(copy.contains("Les branches Git sont conservées"))
        XCTAssertFalse(emptied)
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        // The sheet completion runs on the main queue after dismissal.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertFalse(emptied)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.workspace.rootPath))
    }
}

private struct ArchiveFixture {
    let root: URL
    let source: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.Archives.\(UUID())").resolvingSymlinksInPath()
        source = root.appendingPathComponent("Dépot ' $ test")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try GitWorktree.git(["init", "-b", "dev"], in: source.path)
        try "initial".write(to: source.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        try ".env\n".write(to: source.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try GitWorktree.git(["add", "."], in: source.path)
        try GitWorktree.git(["-c", "commit.gpgsign=false", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Fixture"], in: source.path)
    }
    func worktree() throws -> (ArchivedWorktree, URL) {
        let id = UUID()
        let creation = try GitWorktree.create(projectPath: source.path, projectID: UUID(), sessionID: id,
                                              under: root.appendingPathComponent("Worktrees"))
        return (ArchivedWorktree(id: id, name: "Fixture", workspace: creation.workspace, connectionID: nil, archivedAt: Date()),
                URL(fileURLWithPath: creation.workspace.rootPath))
    }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

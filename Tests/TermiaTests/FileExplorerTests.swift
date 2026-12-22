import AppKit
import XCTest
@testable import Termia
@testable import CodeToolsModule

final class FileExplorerTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-explorer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }
    func testTreeIncludesDotfilesSortsFoldersFirstAndLoadsOnlyExpandedDirectories() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let fs = FileExplorerFileSystem(connection: nil)
        _ = try fs.create(in: directory.path, name: "folder", directory: true)
        _ = try fs.create(in: directory.path, name: ".env.example", directory: false)
        _ = try fs.create(in: directory.path, name: "file10.txt", directory: false)
        _ = try fs.create(in: directory.path, name: "file2.txt", directory: false)
        XCTAssertEqual(try fs.list(directory.path).map(\.name), ["folder", ".env.example", "file2.txt", "file10.txt"])
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: directory)
        view.setRoots([directory.path, directory.path])
        waitUntil { view.outline.numberOfRows == 5 }
        let root = try XCTUnwrap(view.outline.item(atRow: 0) as? ExplorerNode)
        XCTAssertEqual(root.children?.count, 4)
        XCTAssertNil(root.children?.first?.children)
        let other = try fs.create(in: directory.path, name: "other", directory: true)
        view.setRoots([directory.path, other])
        XCTAssertTrue(view.outline.numberOfRows >= 2)
    }
    func testPreviewReuseDoubleClickPinAndEditingKeepIndependentBuffers() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let paths = ["a.swift", "b.swift", "c.swift"].map { directory.appendingPathComponent($0).path }
        for (index, path) in paths.enumerated() { try "let value = \(index)\n".write(toFile: path, atomically: true, encoding: .utf8) }
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: directory)
        view.open(paths[0], pinned: false)
        waitUntil { view.selected?.path == paths[0] }
        XCTAssertTrue(try XCTUnwrap(view.selected).preview)
        view.open(paths[1], pinned: false)
        waitUntil { view.selected?.path == paths[1] }
        XCTAssertEqual(view.documents.count, 1)
        view.open(paths[1], pinned: true)
        XCTAssertFalse(try XCTUnwrap(view.selected).preview)
        view.open(paths[2], pinned: false)
        waitUntil { view.selected?.path == paths[2] }
        XCTAssertEqual(view.documents.count, 2)
        let unchangedTab = view.tabs.arrangedSubviews[0]
        view.editor.textView.string = "let edited = true\n"
        view.editor.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertTrue(try XCTUnwrap(view.selected).dirty)
        XCTAssertFalse(try XCTUnwrap(view.selected).preview)
        XCTAssertTrue(view.tabs.arrangedSubviews[0] === unchangedTab)
        let editedTab = try XCTUnwrap(view.tabs.arrangedSubviews[1] as? ExplorerFileTab)
        XCTAssertTrue(editedTab.dirty)
        XCTAssertFalse(editedTab.preview)
        view.editor.textView.string = "let value = 2\n"
        view.editor.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertFalse(try XCTUnwrap(view.selected).dirty)
        XCTAssertFalse(try XCTUnwrap(view.tabs.arrangedSubviews[1] as? ExplorerFileTab).dirty)
        view.editor.textView.string = "let edited = true\n"
        view.editor.textDidChange(Notification(name: NSText.didChangeNotification))
        view.open(paths[0], pinned: false)
        waitUntil { view.selected?.path == paths[0] }
        XCTAssertEqual(view.documents.count, 3)
        view.open(paths[2], pinned: false)
        XCTAssertEqual(view.editor.textView.string, "let edited = true\n")
        XCTAssertEqual(try String(contentsOfFile: paths[2], encoding: .utf8), "let value = 2\n")
    }
    func testAtomicSavePreservesPermissionsAndSymlinksAndRejectsExternalEdits() throws {
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("script.sh")
        try Data("echo original\n".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: target.path)
        let link = directory.appendingPathComponent("link.sh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let fs = FileExplorerFileSystem(connection: nil)
        let original = try fs.read(link.path)
        try fs.write(link.path, data: Data("echo edited\n".utf8), expected: original.fingerprint)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(try fs.read(target.path).data, Data("echo edited\n".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o751)
        XCTAssertThrowsError(try fs.write(target.path, data: Data("lost update".utf8), expected: original.fingerprint))
        XCTAssertEqual(try fs.read(target.path).data, Data("echo edited\n".utf8))
    }
    func testOpeningEncodedTextNeverChangesBytesAndBinaryRemainsReadOnly() throws {
        let fixtures = [Data("é\r\n".utf8), Data([0xef, 0xbb, 0xbf]) + Data("é\n".utf8),
                        Data([0xff, 0xfe]) + "é\r\n".data(using: .utf16LittleEndian)!,
                        Data([0xfe, 0xff]) + "é\n".data(using: .utf16BigEndian)!]
        for data in fixtures {
            let document = ExplorerDocument(path: "/sample.txt", file: ExplorerFile(data: data), preview: true)
            XCTAssertNotNil(document.text)
            XCTAssertEqual(document.encoded, data)
            XCTAssertFalse(document.dirty)
        }
        let binary = ExplorerDocument(path: "/binary", file: ExplorerFile(data: Data([0, 1, 2, 255])), preview: true)
        XCTAssertNil(binary.text); XCTAssertNil(binary.encoding); XCTAssertFalse(binary.dirty)
    }
    func testEditorCaretStatusFollowsCRLFLinesAndUnicodeColumns() {
        _ = NSApplication.shared
        let content = "a\r\nb\r\n👩"
        let editor = FileExplorerEditor()
        let document = ExplorerDocument(path: "/sample.swift", file: ExplorerFile(data: Data(content.utf8)), preview: false)
        editor.show(document)
        editor.textView.setSelectedRange(NSRange(location: content.utf16.count, length: 0))
        editor.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification))
        XCTAssertTrue(editor.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.contains("Ligne 3, colonne 3    UTF-8    CRLF"))
        XCTAssertEqual(document.encoded, Data(content.utf8))
    }
    func testRecoveryRestoresUnsavedEditsAfterRecreatingTheView() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let path = directory.appendingPathComponent("draft.txt").path
        try "disk".write(toFile: path, atomically: true, encoding: .utf8)
        let session = UUID()
        let first = FileExplorerView(state: FileExplorerState(), session: session, connection: nil, recoveryRoot: directory)
        first.open(path, pinned: true)
        waitUntil { first.selected != nil }
        first.editor.textView.string = "unsaved draft"
        first.editor.textDidChange(Notification(name: NSText.didChangeNotification))
        first.checkpoint()
        let second = FileExplorerView(state: first.state, session: session, connection: nil, recoveryRoot: directory)
        second.open(path, pinned: true)
        waitUntil { second.selected != nil }
        XCTAssertEqual(second.selected?.text, "unsaved draft")
        XCTAssertEqual(second.selected?.original, Data("disk".utf8))
        XCTAssertTrue(try XCTUnwrap(second.selected).dirty)
        let saved = expectation(description: "saved")
        second.save(second.selected) { saved.fulfill() }
        wait(for: [saved], timeout: 5)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "unsaved draft")
        XCTAssertNil(try ExplorerRecovery(session: session, root: directory).load(path))
    }
    func testFileOperationsNeverOverwriteAndAcceptLiteralShellCharacters() throws {
        let directory = try temporaryDirectory()
        let fs = FileExplorerFileSystem(connection: nil)
        let name = "it's $literal `name`.txt"
        let path = try fs.create(in: directory.path, name: name, directory: false)
        XCTAssertThrowsError(try fs.create(in: directory.path, name: name, directory: false))
        XCTAssertThrowsError(try fs.create(in: directory.path, name: "../escape", directory: false))
        let destination = try fs.create(in: directory.path, name: "existing.txt", directory: false)
        XCTAssertThrowsError(try fs.move(path, to: destination))
        let renamed = directory.appendingPathComponent("renamed.txt").path
        try fs.move(path, to: renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed))
        let large = directory.appendingPathComponent("large")
        try Data(count: FileExplorerFileSystem.maximumFileSize + 1).write(to: large)
        XCTAssertThrowsError(try fs.read(large.path))
    }
    func testSaveKeepsEditsMadeWhileAWriteIsInFlight() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let path = directory.appendingPathComponent("concurrent.txt").path
        try "original".write(toFile: path, atomically: true, encoding: .utf8)
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: directory)
        view.open(path, pinned: true)
        waitUntil { view.selected != nil }
        let document = try XCTUnwrap(view.selected)
        document.text = "first save"
        view.queue.async { Thread.sleep(forTimeInterval: 0.05) }
        let saved = expectation(description: "write finished")
        view.save(document) { saved.fulfill() }
        document.text = "newer unsaved edit"
        wait(for: [saved], timeout: 5)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "first save")
        XCTAssertEqual(document.text, "newer unsaved edit")
        XCTAssertTrue(document.dirty)
    }
    func testSessionSelectionAndStateRoundTripRemainCompatible() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Explorer")
        record.fileExplorer = FileExplorerState(paths: ["/tmp/example"], selectedPath: "/tmp/example")
        record.fileExplorerSelected = true
        let copy = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(copy.fileExplorer, record.fileExplorer)
        XCTAssertEqual(copy.fileExplorerSelected, true)
        let run = WorkspaceSession(record: copy, project: nil, appearance: TerminalAppearance())
        run.selectTab(run.selectedTabID)
        XCTAssertNil(copy.fileExplorerSelected)
        copy.fileExplorerSelected = true
        _ = run.addTerminalTab()
        XCTAssertNil(copy.fileExplorerSelected)
        XCTAssertEqual(run.terminalTabs.count, 2)
        let old = try JSONDecoder().decode(SessionRecord.self, from: Data("{\"id\":\"\(UUID())\",\"title\":\"old\"}".utf8))
        XCTAssertNil(old.fileExplorer)
        let menu = SessionTabBar().creationMenu()
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Explorateur de fichiers")).isEnabled)
    }
    func testNativeLayoutAtNarrowAndWideWidths() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let path = directory.appendingPathComponent("sample.swift").path
        try "import Foundation\n\nlet title = \"Mimpli\"\n".write(toFile: path, atomically: true, encoding: .utf8)
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: directory)
        view.directories = { [directory.path] }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.open(path, pinned: true)
        waitUntil { view.selected != nil && view.outline.numberOfRows >= 2 }
        for width: CGFloat in [1000, 400] {
            window.setContentSize(NSSize(width: width, height: 650)); window.layoutIfNeeded(); view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.outline.bounds.width, view.sidebar.bounds.width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(view.outline.visibleRect.width, 150)
            XCTAssertGreaterThan(view.editor.bounds.width, 140)
            XCTAssertEqual(view.editor.textView.string, try String(contentsOfFile: path, encoding: .utf8))
            XCTAssertGreaterThan(view.editor.textView.bounds.width, 100)
        }
        if let output = ProcessInfo.processInfo.environment["TERMISH_PREVIEW_DIR"] {
            window.setContentSize(NSSize(width: 1000, height: 650)); window.layoutIfNeeded(); view.layoutSubtreeIfNeeded()
            window.orderFront(nil); window.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output).appendingPathComponent("explorer.png"))
        }
    }
    func testExplorerRestoresWithoutStartingShellsAndSharesDockGroups() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let defaultsName = "Mimpli.ExplorerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let store = WorkspaceStore(url: directory.appendingPathComponent("workspace.json"))
        let record = SessionRecord(title: "Explorer restored")
        record.directory = directory.path
        record.fileExplorer = FileExplorerState()
        record.fileExplorerSelected = true
        record.localTerminalState = LocalTerminalState(tabs: [
            TerminalTabSnapshot(id: record.id, number: 1, layout: .pane(record.id), activePaneID: record.id)
        ], selectedTabID: record.id, panes: [LocalTerminalPane(id: record.id, directory: directory.path, codexThreadID: nil)])
        var document = WorkspaceDocument(); document.sessions = [record]; document.selectedSessionID = record.id
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.layoutIfNeeded(); controller.loadProjects()
        defer { controller.stopAll(); window.close() }
        let run = try XCTUnwrap(controller.runs[record.id])
        let explorerID = try XCTUnwrap(run.record.fileExplorer?.id)
        XCTAssertFalse(try XCTUnwrap(run.focusedPane).terminal.isRunning)
        XCTAssertEqual(controller.dockLayout(for: run).selected, explorerID)
        XCTAssertNotNil(controller.detail.dock.onFileExplorer)
        _ = try controller.controlMoveTab(["tab_id": explorerID.uuidString, "target_tab_id": run.selectedTabID.uuidString, "position": "right"])
        XCTAssertEqual(run.record.dockLayout?.root.groups.count, 2)
        XCTAssertEqual(Set(run.record.dockLayout?.root.groups.flatMap(\.tabs) ?? []), [run.selectedTabID, explorerID])
        run.focusedPane?.state = .failed
        XCTAssertTrue(controller.closeFileExplorer(explorerID))
        XCTAssertEqual(run.record.dockLayout?.root.groups.count, 1)
        XCTAssertEqual(run.panes.count, 1)
        XCTAssertEqual(run.record.fileExplorer?.isOpen, false)
        controller.showFileExplorer()
        XCTAssertEqual(run.record.fileExplorer?.isOpen, true)
        XCTAssertEqual(controller.dockLayout(for: run).selected, explorerID)
    }
    private final class MockVisibilityWindow: NSWindow {
        var simulatedOcclusionState: NSWindow.OcclusionState
        var simulatedMiniaturized: Bool

        override var occlusionState: NSWindow.OcclusionState {
            simulatedOcclusionState
        }

        override var isMiniaturized: Bool {
            simulatedMiniaturized
        }

        init(
            occlusionState: NSWindow.OcclusionState = .visible,
            isMiniaturized: Bool = false
        ) {
            self.simulatedOcclusionState = occlusionState
            self.simulatedMiniaturized = isMiniaturized
            super.init(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                styleMask: [.titled, .resizable, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            isReleasedWhenClosed = false
        }
    }

    func testLazyTreeCellsUseTheWholeSidebarWidth() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try "example".write(to: folder.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        try "example".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: root)
        view.directories = { [root.path] }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        waitUntil { view.outline.numberOfRows == 3 }
        let child = try XCTUnwrap(view.outline.item(atRow: 1))
        view.outline.expandItem(child)
        waitUntil { view.outline.numberOfRows == 4 }
        for row in 0..<view.outline.numberOfRows {
            let cell = try XCTUnwrap(view.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            XCTAssertGreaterThan(try XCTUnwrap(cell.textField).bounds.width, 120)
        }
    }

    func testFileExplorerSuspendsPollingWhenOccludedOrMiniaturizedAndRefreshesOnForegroundReturn() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        try "initial".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        var directoryQueryCount = 0
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil, recoveryRoot: root)
        view.directories = {
            directoryQueryCount += 1
            return [root.path]
        }

        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        window.contentView = view
        defer { window.contentView = nil; window.close() }

        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertNotNil(view.timer)
        XCTAssertEqual(view.pollingInterval, 2)
        waitUntil { view.outline.numberOfRows == 2 }

        // Duplicate visible notifications must not trigger redundant refreshes.
        let countAfterAttach = directoryQueryCount
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertEqual(directoryQueryCount, countAfterAttach)

        // Occluding the window suspends the polling timer.
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)
        XCTAssertNil(view.timer)

        // Create a file while occluded; miniaturizing/deminiaturizing while still occluded stays suspended.
        try "added while occluded".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countAfterAttach)

        // Returning to foreground resumes polling and immediately refreshes roots and loaded directories.
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countAfterAttach + 1)
        waitUntil { view.outline.numberOfRows == 3 }

        // Miniaturizing suspends the polling timer; deminiaturizing resumes and refreshes immediately.
        let countBeforeMiniaturize = directoryQueryCount
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)

        try "added while miniaturized".write(to: root.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countBeforeMiniaturize + 1)
        waitUntil { view.outline.numberOfRows == 4 }

        // Returning to foreground while hidden resumes the timer without triggering an immediate refresh.
        view.isHidden = true
        let countWhileHidden = directoryQueryCount
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countWhileHidden)
        view.isHidden = false

        // Detaching from the window stops polling and removes notification observers.
        window.contentView = nil
        XCTAssertFalse(view.isPollingTimerActive)
        let countAfterDetach = directoryQueryCount
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countAfterDetach)
    }

    func testLocalListDetectsDirectorySymlinksAndRenameUpdatesEditorMetadata() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let realDir = root.appendingPathComponent("target-dir")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let linkDir = root.appendingPathComponent("linked-dir")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let fs = FileExplorerFileSystem(connection: nil)
        let entries = try fs.list(root.path)
        let linked = try XCTUnwrap(entries.first(where: { $0.name == "linked-dir" }))
        XCTAssertTrue(linked.directory)
        XCTAssertTrue(linked.symbolicLink)

        // Renaming an open file updates breadcrumb & toolTip immediately.
        let file = root.appendingPathComponent("hello.txt")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)
        let view = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil)
        view.directories = { [root.path] }
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        window.contentView = view
        defer { window.close() }

        view.open(file.path, pinned: true)
        waitUntil { view.selected?.path == file.path }
        let renamed = root.appendingPathComponent("hello.swift")
        view.move(file.path, to: renamed.path)
        waitUntil { view.selected?.path == renamed.path }
        XCTAssertEqual(view.editor.breadcrumb.stringValue, "hello.swift")
        XCTAssertEqual(view.editor.breadcrumb.toolTip, renamed.path)
    }
}

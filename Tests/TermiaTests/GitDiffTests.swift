import AppKit
import XCTest
@testable import Termia
@testable import CodeToolsModule

final class GitDiffTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-gitdiff-" + UUID().uuidString)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    @discardableResult
    private func git(_ args: [String], in directory: URL) throws -> String {
        try GitWorktree.git(args, in: directory.path)
    }

    private func initRepo(in directory: URL) throws {
        try git(["init", "-b", "main", "--quiet"], in: directory)
        try git(["config", "user.name", "Mimpli Test"], in: directory)
        try git(["config", "user.email", "test@mimpli.invalid"], in: directory)
        try git(["config", "commit.gpgsign", "false"], in: directory)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testStatusPorcelainZParserHandlesUnicodeSpacesRenamesAndUnmerged() {
        var bytes = Data()
        func append(_ string: String) {
            bytes.append(Data(string.utf8))
            bytes.append(0)
        }
        append(" M Sources/Hello World.swift")
        append("MM café/résumé.md")
        append("R  new name.txt")
        append("old name.txt")
        append("?? untracked file.json")
        append("UU conflict.swift")
        append("!! ignored.log")

        let entries = GitDiffParser.parseStatusPorcelainZ(bytes)
        XCTAssertEqual(entries.count, 5)
        XCTAssertEqual(entries[0].path, "Sources/Hello World.swift")
        XCTAssertFalse(entries[0].hasStagedChanges)
        XCTAssertTrue(entries[0].hasUnstagedChanges)
        XCTAssertEqual(entries[0].status(for: .unstaged), .modified)

        XCTAssertEqual(entries[1].path, "café/résumé.md")
        XCTAssertTrue(entries[1].hasStagedChanges)
        XCTAssertTrue(entries[1].hasUnstagedChanges)

        XCTAssertEqual(entries[2].path, "new name.txt")
        XCTAssertEqual(entries[2].oldPath, "old name.txt")
        XCTAssertEqual(entries[2].status(for: .staged), .renamed)

        XCTAssertEqual(entries[3].path, "untracked file.json")
        XCTAssertTrue(entries[3].isUntracked)
        XCTAssertEqual(entries[3].status(for: .all), .untracked)

        XCTAssertEqual(entries[4].path, "conflict.swift")
        XCTAssertTrue(entries[4].isUnmerged)
        XCTAssertEqual(entries[4].status(for: .all), .unmerged)
    }

    func testUnifiedDiffParserSplitAlignmentAndIntralineSpans() throws {
        let raw = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1111111..2222222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,4 +1,5 @@
         import Foundation
        -let greeting = "Hello"
        +let greeting = "Bonjour"
        +let live = true
         print(greeting)
        diff --git a/Assets/logo.png b/Assets/logo.png
        new file mode 100644
        Binary files /dev/null and b/Assets/logo.png differ
        """

        let files = GitDiffParser.parseUnifiedDiff(raw)
        XCTAssertEqual(files.count, 2)

        let swift = files[0]
        XCTAssertEqual(swift.path, "Sources/App.swift")
        XCTAssertEqual(swift.status, .modified)
        XCTAssertEqual(swift.additions, 2)
        XCTAssertEqual(swift.deletions, 1)
        XCTAssertEqual(swift.hunks.count, 1)
        XCTAssertEqual(swift.hunks[0].lines.count, 5)
        XCTAssertEqual(swift.hunks[0].lines[1].oldLineNumber, 2)
        XCTAssertNil(swift.hunks[0].lines[1].newLineNumber)
        XCTAssertEqual(swift.hunks[0].lines[2].newLineNumber, 2)
        XCTAssertEqual(swift.hunks[0].lines[3].newLineNumber, 3)

        let png = files[1]
        XCTAssertEqual(png.path, "Assets/logo.png")
        XCTAssertEqual(png.status, .added)
        XCTAssertTrue(png.isBinary)

        let splitRows = GitDiffParser.splitRows(for: [swift], includeFileHeaders: false)
        // 1 hunk header + 4 aligned rows (context, paired del/add, empty/add, context)
        XCTAssertEqual(splitRows.count, 5)
        guard case .pair(let left, let right, let leftSpans, let rightSpans) = splitRows[2].kind else {
            return XCTFail("Expected paired modification row")
        }
        XCTAssertEqual(left?.text, "let greeting = \"Hello\"")
        XCTAssertEqual(right?.text, "let greeting = \"Bonjour\"")
        XCTAssertEqual(leftSpans, [NSRange(location: 16, length: 5)])
        XCTAssertEqual(rightSpans, [NSRange(location: 16, length: 7)])

        guard case .pair(let fillerLeft, let addedRight, _, _) = splitRows[3].kind else {
            return XCTFail("Expected filler + addition row")
        }
        XCTAssertNil(fillerLeft)
        XCTAssertEqual(addedRight?.text, "let live = true")
    }

    func testServiceHandlesUnbornHeadScopesUntrackedStageUnstageDiscardAndNonRepo() throws {
        let nonRepo = try temporaryDirectory()
        let service = GitDiffService(connection: nil)
        let missing = try service.snapshot(directories: [nonRepo.path], scope: .all)
        XCTAssertFalse(missing.isRepository)
        XCTAssertTrue(missing.files.isEmpty)

        let repo = try temporaryDirectory()
        try initRepo(in: repo)

        // Unborn HEAD with untracked file
        let firstFile = repo.appendingPathComponent("hello.swift")
        try "let a = 1\n".write(to: firstFile, atomically: true, encoding: .utf8)
        let unborn = try service.snapshot(directories: [repo.path], scope: .all)
        XCTAssertTrue(unborn.isRepository)
        XCTAssertFalse(unborn.hasHead)
        XCTAssertEqual(unborn.branch, "main")
        XCTAssertEqual(unborn.files.map(\.path), ["hello.swift"])
        XCTAssertEqual(unborn.files.first?.status, .untracked)
        XCTAssertEqual(unborn.files.first?.additions, 1)

        // Stage & commit initial version
        try service.stage(path: "hello.swift", in: repo.path)
        let unbornStaged = try service.snapshot(directories: [repo.path], scope: .staged)
        XCTAssertEqual(unbornStaged.files.map(\.path), ["hello.swift"])
        XCTAssertEqual(unbornStaged.files.first?.status, .added)
        try git(["commit", "-m", "Initial"], in: repo)

        // Clean repo
        let clean = try service.snapshot(directories: [repo.path], scope: .all)
        XCTAssertTrue(clean.hasHead)
        XCTAssertTrue(clean.files.isEmpty)

        // Modify tracked file + add staged file + add untracked binary & text files
        try "let a = 2\nlet b = 3\n".write(to: firstFile, atomically: true, encoding: .utf8)
        let stagedFile = repo.appendingPathComponent("staged.txt")
        try "staged line\n".write(to: stagedFile, atomically: true, encoding: .utf8)
        try service.stage(path: "staged.txt", in: repo.path)

        let untrackedText = repo.appendingPathComponent("notes.md")
        try "# Notes\nLine 2\n".write(to: untrackedText, atomically: true, encoding: .utf8)
        let untrackedBin = repo.appendingPathComponent("blob.bin")
        try Data([0x00, 0x01, 0x02, 0xff]).write(to: untrackedBin)

        let all = try service.snapshot(directories: [repo.path], scope: .all)
        XCTAssertEqual(all.counts, GitDiffScopeCounts(all: 4, unstaged: 3, staged: 1))
        XCTAssertEqual(all.files.map(\.path), ["blob.bin", "hello.swift", "notes.md", "staged.txt"])
        XCTAssertTrue(try XCTUnwrap(all.files.first { $0.path == "blob.bin" }).isBinary)
        XCTAssertEqual(all.files.first { $0.path == "hello.swift" }?.additions, 2)
        XCTAssertEqual(all.files.first { $0.path == "hello.swift" }?.deletions, 1)
        XCTAssertEqual(all.files.first { $0.path == "notes.md" }?.additions, 2)

        let unstaged = try service.snapshot(directories: [repo.path], scope: .unstaged)
        XCTAssertEqual(unstaged.files.map(\.path), ["blob.bin", "hello.swift", "notes.md"])

        let staged = try service.snapshot(directories: [repo.path], scope: .staged)
        XCTAssertEqual(staged.files.map(\.path), ["staged.txt"])

        // Unstage & discard
        try service.unstage(path: "staged.txt", hasHead: true, in: repo.path)
        let afterUnstage = try service.snapshot(directories: [repo.path], scope: .staged)
        XCTAssertTrue(afterUnstage.files.isEmpty)

        let modified = try XCTUnwrap(all.files.first { $0.path == "hello.swift" })
        try service.discard(file: modified, scope: .all, hasHead: true, in: repo.path)
        XCTAssertEqual(try String(contentsOf: firstFile, encoding: .utf8), "let a = 1\n")
    }

    func testLiveFSEventsUpdateGitDiffViewInRealTimeAndRenderBothModes() throws {
        _ = NSApplication.shared
        let repo = try temporaryDirectory()
        try initRepo(in: repo)
        let file = repo.appendingPathComponent("Feature.swift")
        try "struct Feature {\n    let title = \"Old\"\n}\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-m", "Add Feature"], in: repo)

        let view = GitDiffView(state: GitDiffState(), connection: nil)
        view.directories = { [repo.path] }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { view.stopMonitoring(); window.close() }

        waitUntil { view.snapshot?.isRepository == true && view.snapshot?.files.isEmpty == true }

        // Mutate a tracked file and add a new file on disk: FSEvents updates the view automatically!
        try "struct Feature {\n    let title = \"Live\"\n    let enabled = true\n}\n".write(to: file, atomically: true, encoding: .utf8)
        try "// New file\nlet version = 2\n".write(to: repo.appendingPathComponent("NewFile.swift"), atomically: true, encoding: .utf8)

        waitUntil(timeout: 5) {
            view.snapshot?.files.map(\.path) == ["Feature.swift", "NewFile.swift"]
        }
        XCTAssertTrue(view.codeView.unifiedText.string.contains("let title = \"Live\""))
        XCTAssertTrue(view.codeView.unifiedText.string.contains("let version = 2"))

        // Switch to Split mode and verify both sides stay aligned
        view.setViewMode(.split)
        XCTAssertEqual(view.codeView.leftText.rows.count, view.codeView.rightText.rows.count)
        XCTAssertTrue(view.codeView.leftText.string.contains("let title = \"Old\""))
        XCTAssertTrue(view.codeView.rightText.string.contains("let title = \"Live\""))

        // Verify layout at both wide and narrow docked widths
        for width: CGFloat in [1000, 420] {
            window.setContentSize(NSSize(width: width, height: 640))
            window.layoutIfNeeded()
            view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(view.sidebar.bounds.width, 150)
            XCTAssertGreaterThan(view.diffArea.bounds.width, 175)
        }

        if let output = ProcessInfo.processInfo.environment["TERMISH_PREVIEW_DIR"] {
            let previousAppearance = NSApp.appearance
            defer { NSApp.appearance = previousAppearance; WorkspaceTheme.refresh() }
            try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
            for (name, mode, appearance) in [
                ("gitdiff-unified-night.png", GitDiffViewMode.unified, NSAppearance.Name.darkAqua),
                ("gitdiff-split-night.png", GitDiffViewMode.split, NSAppearance.Name.darkAqua),
                ("gitdiff-unified-day.png", GitDiffViewMode.unified, NSAppearance.Name.aqua),
            ] {
                NSApp.appearance = NSAppearance(named: appearance)
                WorkspaceTheme.refresh()
                view.setViewMode(mode)
                window.setContentSize(NSSize(width: 1000, height: 640))
                window.layoutIfNeeded()
                view.layoutSubtreeIfNeeded()
                window.orderFront(nil)
                window.displayIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
                XCTAssertEqual(view.codeView.unifiedText.frame.origin, .zero)
                XCTAssertEqual(view.codeView.leftText.frame.origin, .zero)
                XCTAssertEqual(view.codeView.rightText.frame.origin, .zero)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: output).appendingPathComponent(name)
                )
            }
        }
    }

    func testSessionCreationMenuStateRoundTripAndDockSharing() throws {
        _ = NSApplication.shared
        let bar = SessionTabBar()
        let menu = bar.creationMenu()
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Git Diff")).isEnabled)

        let record = SessionRecord(title: "Git Diff Session")
        record.gitDiff = GitDiffState(selectedPath: "README.md", scope: .unstaged, viewMode: .split)
        record.gitDiffSelected = true
        let copy = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(copy.gitDiff, record.gitDiff)
        XCTAssertEqual(copy.gitDiffSelected, true)

        let session = WorkspaceSession(record: copy, project: nil, appearance: TerminalAppearance())
        session.selectTab(session.selectedTabID)
        XCTAssertNil(copy.gitDiffSelected)
        copy.gitDiffSelected = true
        _ = session.addTerminalTab()
        XCTAssertNil(copy.gitDiffSelected)

        // Backwards compatibility with older workspace.json documents
        let legacy = try JSONDecoder().decode(SessionRecord.self, from: Data("{\"id\":\"\(UUID())\",\"title\":\"old\"}".utf8))
        XCTAssertNil(legacy.gitDiff)
        XCTAssertNil(legacy.gitDiffSelected)

        // Full WorkspaceController restore + dock side-by-side + close/reopen + control snapshot
        let directory = try temporaryDirectory()
        try initRepo(in: directory)
        let suite = "Mimpli.GitDiffTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WorkspaceStore(url: directory.appendingPathComponent("workspace.json"))
        let savedRecord = SessionRecord(title: "Diff restored")
        savedRecord.directory = directory.path
        savedRecord.gitDiff = GitDiffState()
        savedRecord.gitDiffSelected = true
        savedRecord.localTerminalState = LocalTerminalState(
            tabs: [TerminalTabSnapshot(id: savedRecord.id, number: 1, layout: .pane(savedRecord.id), activePaneID: savedRecord.id)],
            selectedTabID: savedRecord.id,
            panes: [LocalTerminalPane(id: savedRecord.id, directory: directory.path, codexThreadID: nil)]
        )
        var doc = WorkspaceDocument()
        doc.sessions = [savedRecord]
        doc.selectedSessionID = savedRecord.id
        try store.save(doc)

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.layoutIfNeeded()
        controller.loadProjects()
        defer { controller.stopAll(); window.close() }

        let run = try XCTUnwrap(controller.runs[savedRecord.id])
        let diffID = try XCTUnwrap(run.record.gitDiff?.id)
        XCTAssertFalse(try XCTUnwrap(run.focusedPane).terminal.isRunning)
        XCTAssertEqual(controller.dockLayout(for: run).selected, diffID)
        XCTAssertNotNil(controller.detail.dock.onGitDiff)

        let snapshot = controller.controlSnapshot()
        let sessions = try XCTUnwrap(snapshot["sessions"] as? [[String: Any]])
        let diffMeta = try XCTUnwrap(sessions.first?["git_diff"] as? [String: Any])
        XCTAssertEqual(diffMeta["id"] as? String, diffID.uuidString)
        XCTAssertEqual(diffMeta["selected"] as? Bool, true)

        _ = try controller.controlMoveTab([
            "tab_id": diffID.uuidString,
            "target_tab_id": run.selectedTabID.uuidString,
            "position": "right",
        ])
        XCTAssertEqual(run.record.dockLayout?.root.groups.count, 2)
        XCTAssertEqual(Set(run.record.dockLayout?.root.groups.flatMap(\.tabs) ?? []), [run.selectedTabID, diffID])

        run.focusedPane?.state = .failed
        XCTAssertTrue(controller.closeGitDiff(diffID))
        XCTAssertEqual(run.record.dockLayout?.root.groups.count, 1)
        XCTAssertEqual(run.record.gitDiff?.isOpen, false)

        controller.showGitDiff()
        XCTAssertEqual(run.record.gitDiff?.isOpen, true)
        XCTAssertEqual(controller.dockLayout(for: run).selected, diffID)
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
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                styleMask: [.titled, .resizable, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            isReleasedWhenClosed = false
        }
    }

    func testWatcherCanonicalRootsKeepSeparateWorktreeGitDir() throws {
        let root = try temporaryDirectory()
        let innerGit = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: innerGit, withIntermediateDirectories: true)
        let worktreeGit = try temporaryDirectory()

        XCTAssertEqual(GitDiffWatcher.canonicalWatchRoots([root.path, innerGit.path]), [root.path])
        XCTAssertEqual(Set(GitDiffWatcher.canonicalWatchRoots([root.path, worktreeGit.path])), Set([root.path, worktreeGit.path]))
        XCTAssertTrue(GitDiffWatcher.shouldIgnore(path: root.path + "/.git/objects/ab/1234"))
        XCTAssertTrue(GitDiffWatcher.shouldIgnore(path: root.path + "/.git/index.lock"))
        XCTAssertFalse(GitDiffWatcher.shouldIgnore(path: root.path + "/.git/index"))
        XCTAssertFalse(GitDiffWatcher.shouldIgnore(path: root.path + "/Sources/Main.swift"))

        let watcher = GitDiffWatcher()
        XCTAssertFalse(watcher.isWatching)
        watcher.watch(paths: [root.path])
        XCTAssertTrue(watcher.isWatching)
        watcher.stop()
        XCTAssertFalse(watcher.isWatching)
    }

    func testGitDiffViewSuspendsPollingWhenOccludedOrMiniaturizedAndRefreshesOnForegroundReturn() throws {
        _ = NSApplication.shared
        let repo = try temporaryDirectory()
        try initRepo(in: repo)
        let file = repo.appendingPathComponent("App.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-m", "Initial"], in: repo)

        var directoryQueryCount = 0
        let view = GitDiffView(state: GitDiffState(), connection: nil)
        view.directories = {
            directoryQueryCount += 1
            return [repo.path]
        }

        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        window.contentView = view
        defer { view.stopMonitoring(); window.close() }

        XCTAssertTrue(view.isPollingTimerActive)
        waitUntil { view.snapshot?.isRepository == true }
        XCTAssertGreaterThanOrEqual(view.pollingInterval, 15.0)
        XCTAssertLessThanOrEqual(view.pollingInterval, 30.0)
        XCTAssertTrue(view.isPollingTimerActive)

        // Duplicate visible notifications must not trigger redundant refreshes.
        let countAfterAttach = directoryQueryCount
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertEqual(directoryQueryCount, countAfterAttach)

        // Occluding the window suspends the periodic timer.
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)

        // Miniaturizing/deminiaturizing while still occluded must not resume polling or refresh.
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countAfterAttach)

        // Returning to foreground resumes polling and triggers an immediate refresh.
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(directoryQueryCount, countAfterAttach + 1)

        // Miniaturizing suspends the periodic timer; deminiaturizing resumes and refreshes immediately.
        let countBeforeMiniaturize = directoryQueryCount
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(view.isPollingTimerActive)

        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(view.isPollingTimerActive)
        waitUntil { directoryQueryCount == countBeforeMiniaturize + 1 }

        // Wait for the in-flight refresh to settle before testing hidden foreground return.
        view.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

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

    func testGitDiffViewPollingIntervalReconcilesWithWatcherState() throws {
        _ = NSApplication.shared
        let nonRepo = try temporaryDirectory()
        let repo = try temporaryDirectory()
        try initRepo(in: repo)
        try "let a = 1\n".write(to: repo.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)

        var activeDirectory = nonRepo.path
        let view = GitDiffView(state: GitDiffState(), connection: nil)
        view.directories = { [activeDirectory] }

        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        window.contentView = view
        defer { view.stopMonitoring(); window.close() }

        waitUntil { view.snapshot != nil && view.snapshot?.isRepository == false }
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(view.pollingInterval, 2.0)

        // Switching to a local repository activates FSEvents and spaces the fallback polling interval.
        activeDirectory = repo.path
        view.refreshNow()
        waitUntil { view.snapshot?.isRepository == true }
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertGreaterThanOrEqual(view.pollingInterval, 15.0)
        XCTAssertLessThanOrEqual(view.pollingInterval, 30.0)

        // Switching back to a non-repo stops the watcher and restores the shorter fallback interval.
        activeDirectory = nonRepo.path
        view.refreshNow()
        waitUntil { view.snapshot?.isRepository == false }
        XCTAssertTrue(view.isPollingTimerActive)
        XCTAssertEqual(view.pollingInterval, 2.0)
    }

    func testParserHandlesSpacedHeaderTabsCombinedDiffsAndEmbeddedBSlashPaths() {
        let diff = """
        diff --git a/My Notes.md b/My Notes.md
        --- a/My Notes.md\t
        +++ b/My Notes.md\t
        @@ -1,1 +1,1 @@
        -old
        +new
        diff --cc conflict.txt
        index 1111111,2222222..0000000
        --- a/conflict.txt
        +++ b/conflict.txt
        @@@ -1,1 -1,1 +1,3 @@@
        ++<<<<<<< HEAD
         base
        ++=======
        diff --git a/Assets/part b/logo.png b/Assets/part b/logo.png
        Binary files a/Assets/part b/logo.png and b/Assets/part b/logo.png differ
        """
        let files = GitDiffParser.parseUnifiedDiff(diff)
        XCTAssertEqual(files.count, 3)
        XCTAssertEqual(files[0].path, "My Notes.md")
        XCTAssertEqual(files[0].hunks.count, 1)
        XCTAssertEqual(files[1].path, "conflict.txt")
        XCTAssertEqual(files[1].status, .unmerged)
        XCTAssertEqual(files[1].hunks.count, 1)
        XCTAssertEqual(files[2].path, "Assets/part b/logo.png")
        XCTAssertTrue(files[2].isBinary)
    }

    func testDiscardRenamedFileRestoresOldPathAndRemovesNewPathAndHandlesDanglingSymlink() throws {
        let repo = try temporaryDirectory()
        try initRepo(in: repo)
        let original = repo.appendingPathComponent("old.txt")
        let renamed = repo.appendingPathComponent("new.txt")
        try "hello\n".write(to: original, atomically: true, encoding: .utf8)
        let service = GitDiffService(connection: nil)
        _ = try service.runGit(["add", "old.txt"], in: repo.path, allowOptionalLocks: true)
        _ = try service.runGit(["commit", "-m", "init"], in: repo.path, allowOptionalLocks: true)
        _ = try service.runGit(["mv", "old.txt", "new.txt"], in: repo.path, allowOptionalLocks: true)

        let snap = try service.snapshot(directories: [repo.path], scope: .all)
        let renamedFile = try XCTUnwrap(snap.files.first(where: { $0.path == "new.txt" }))
        XCTAssertEqual(renamedFile.oldPath, "old.txt")

        try service.discard(file: renamedFile, scope: .all, hasHead: snap.hasHead, in: repo.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        let afterSnap = try service.snapshot(directories: [repo.path], scope: .all)
        XCTAssertTrue(afterSnap.files.isEmpty)

        // Dangling untracked symlink should be removed without throwing or leaving it behind.
        let dangling = repo.appendingPathComponent("dangling-link")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/target")
        let symSnap = try service.snapshot(directories: [repo.path], scope: .all)
        let symFile = try XCTUnwrap(symSnap.files.first(where: { $0.path == "dangling-link" }))
        try service.discard(file: symFile, scope: .all, hasHead: symSnap.hasHead, in: repo.path)
        var st = stat()
        XCTAssertNotEqual(lstat(dangling.path, &st), 0)

        // GitDiffWatcher must NOT ignore user Cargo.lock inside a path containing /worktrees/.
        XCTAssertFalse(GitDiffWatcher.shouldIgnore(path: "/Users/me/worktrees/my-app/Cargo.lock"))
        XCTAssertTrue(GitDiffWatcher.shouldIgnore(path: "/Users/me/repo/.git/worktrees/feat/index.lock"))
    }

    func testGitDiffServiceMapsTimeoutTruncatesStdoutAndBoundsStderr() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-gitdiff-subproc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func makeScript(_ body: String, name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        let service = GitDiffService(connection: nil)

        let slowScript = try makeScript("trap '' TERM; while :; do sleep 0.05; done", name: "slow-diff")
        XCTAssertThrowsError(
            try service.runGit([], in: root.path, executableURL: slowScript, timeout: 0.15, killGracePeriod: 0.15)
        ) { error in
            guard let failure = error as? GitDiffService.Failure else {
                return XCTFail("Expected GitDiffService.Failure, got \(error)")
            }
            XCTAssertTrue(failure.message.localizedCaseInsensitiveContains("timed out"))
        }

        let bigOutputScript = try makeScript("dd if=/dev/zero bs=4096 count=32 2>/dev/null", name: "big-diff")
        let truncated = try service.runGit([], in: root.path, maxBytes: 1024, executableURL: bigOutputScript, timeout: 5, killGracePeriod: 0.15)
        XCTAssertTrue(truncated.truncated)
        XCTAssertEqual(truncated.data.count, 1024)

        let bigStderrScript = try makeScript("dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null; printf 'diff-ok'", name: "big-err")
        let boundedErr = try service.runGit([], in: root.path, maxBytes: 1024, executableURL: bigStderrScript, timeout: 5, maxErrorBytes: 256)
        XCTAssertFalse(boundedErr.truncated)
        XCTAssertEqual(boundedErr.text, "diff-ok")

        let failScript = try makeScript("printf 'bad ref\\n' >&2; exit 128", name: "fail-diff")
        XCTAssertThrowsError(
            try service.runGit([], in: root.path, executableURL: failScript, timeout: 5)
        ) { error in
            guard let failure = error as? GitDiffService.Failure else {
                return XCTFail("Expected GitDiffService.Failure, got \(error)")
            }
            XCTAssertEqual(failure.message, "bad ref")
        }

        let locksScript = try makeScript("printf '%s' \"${GIT_OPTIONAL_LOCKS:-unset}\"", name: "locks-git")
        XCTAssertEqual(try service.runGit([], in: root.path, allowOptionalLocks: false, executableURL: locksScript).text, "0")
        XCTAssertEqual(try service.runGit([], in: root.path, allowOptionalLocks: true, executableURL: locksScript).text, "unset")
    }
}

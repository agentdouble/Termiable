import AppKit
import BrowserModel
import ChatableModule
import TerminalCore
import XCTest
@testable import Termia

private final class TabCloseStubClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        private(set) var cancelled = false
        func cancel() { cancelled = true }
    }
    struct Turn {
        let request: ChatableTurnRequest
        let handle = Handle()
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }
    private let lock = NSLock()
    private var recorded: [Turn] = []
    var turns: [Turn] { lock.withLock { recorded } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let turn = Turn(request: request, onComplete: onComplete)
        lock.withLock { recorded.append(turn) }
        return turn.handle
    }
}

@MainActor
final class TabClosingTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        tempDirs.forEach { try? FileManager.default.removeItem(at: $0) }
        tempDirs.removeAll()
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-tab-close-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    private func makeController(
        document: WorkspaceDocument,
        root: URL,
        size: NSSize = NSSize(width: 1040, height: 640)
    ) throws -> (WorkspaceController, NSWindow) {
        _ = NSApplication.shared
        let suite = "Mimpli.TabClosingTests.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.layoutIfNeeded()
        controller.loadProjects()
        window.layoutIfNeeded()
        return (controller, window)
    }

    private func dummyEvent() throws -> NSEvent {
        try XCTUnwrap(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        ))
    }

    private func middleClickEvents(in view: NSView, window: NSWindow, upInside: Bool = true) throws -> (NSEvent, NSEvent) {
        let centerInWindow = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let upInWindow = upInside ? centerInWindow : NSPoint(x: -50, y: -50)
        // NSEvent(cgEvent:) derives locationInWindow from top-left screen coordinates relative to the primary screen.
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        func cgPoint(from windowPoint: NSPoint) -> CGPoint {
            let screenPoint = window.convertPoint(toScreen: windowPoint)
            return CGPoint(x: screenPoint.x, y: screenHeight - screenPoint.y)
        }
        let source = CGEventSource(stateID: .privateState)
        let cgDown = try XCTUnwrap(CGEvent(mouseEventSource: source, mouseType: .otherMouseDown,
                                           mouseCursorPosition: cgPoint(from: centerInWindow), mouseButton: .center))
        cgDown.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        let cgUp = try XCTUnwrap(CGEvent(mouseEventSource: source, mouseType: .otherMouseUp,
                                         mouseCursorPosition: cgPoint(from: upInWindow), mouseButton: .center))
        cgUp.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        let down = try XCTUnwrap(NSEvent(cgEvent: cgDown))
        let up = try XCTUnwrap(NSEvent(cgEvent: cgUp))
        // Re-anchor into window coordinates when the offscreen test window has no WindowServer match.
        let downDelta = NSPoint(x: centerInWindow.x - down.locationInWindow.x, y: centerInWindow.y - down.locationInWindow.y)
        if abs(downDelta.x) > 1 || abs(downDelta.y) > 1 {
            let adjustedDown = try XCTUnwrap(CGEvent(
                mouseEventSource: source,
                mouseType: .otherMouseDown,
                mouseCursorPosition: CGPoint(x: cgDown.location.x + downDelta.x, y: cgDown.location.y - downDelta.y),
                mouseButton: .center
            ))
            let adjustedUp = try XCTUnwrap(CGEvent(
                mouseEventSource: source,
                mouseType: .otherMouseUp,
                mouseCursorPosition: CGPoint(x: cgUp.location.x + downDelta.x, y: cgUp.location.y - downDelta.y),
                mouseButton: .center
            ))
            return (try XCTUnwrap(NSEvent(cgEvent: adjustedDown)), try XCTUnwrap(NSEvent(cgEvent: adjustedUp)))
        }
        return (down, up)
    }

    // MARK: - Tab Control UI (Active/Hover Close Button, No Title Shift, Middle-Click, Context Menu)

    func testCloseButtonVisibleOnActiveAndHoveredTabsWithoutMovingTitle() throws {
        _ = NSApplication.shared
        let bar = SessionTabBar()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 36),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }

        let a = UUID(), b = UUID(), c = UUID()
        bar.update([
            .init(id: a, title: "Terminal"),
            .init(id: b, title: "Chatable", symbol: "bubble.left.and.bubble.right"),
            .init(id: c, title: "Navigateur", symbol: "globe"),
        ], selectedID: a)
        window.layoutIfNeeded()
        bar.layoutSubtreeIfNeeded()

        XCTAssertEqual(bar.tabControls.count, 3)
        let activeTab = bar.tabControls[0]
        let inactiveTab = bar.tabControls[1]

        // Active tab shows close button immediately; inactive tab hides it visually until hovered.
        XCTAssertFalse(activeTab.closeButton.isHidden)
        XCTAssertEqual(activeTab.closeButton.alphaValue, 1)
        XCTAssertFalse(inactiveTab.closeButton.isHidden)
        XCTAssertEqual(inactiveTab.closeButton.alphaValue, 0)

        let titleFrameBeforeHover = inactiveTab.selectButton.frame
        let hoverEvent = try dummyEvent()
        inactiveTab.mouseEntered(with: hoverEvent)
        inactiveTab.layoutSubtreeIfNeeded()
        XCTAssertEqual(inactiveTab.closeButton.alphaValue, 1)
        XCTAssertEqual(inactiveTab.selectButton.frame, titleFrameBeforeHover,
                       "Hovering an inactive tab must never move the title")

        inactiveTab.mouseExited(with: hoverEvent)
        inactiveTab.layoutSubtreeIfNeeded()
        XCTAssertEqual(inactiveTab.closeButton.alphaValue, 0)
        XCTAssertEqual(inactiveTab.selectButton.frame, titleFrameBeforeHover)

        // Single tab still exposes its close button.
        bar.update([.init(id: a, title: "Terminal")], selectedID: a)
        window.layoutIfNeeded()
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.tabControls.count, 1)
        XCTAssertFalse(bar.tabControls[0].closeButton.isHidden)
        XCTAssertEqual(bar.tabControls[0].closeButton.alphaValue, 1)
    }

    func testMiddleClickAndContextMenuActionsOnTabStrip() throws {
        _ = NSApplication.shared
        let bar = SessionTabBar()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 36),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }

        let a = UUID(), b = UUID(), c = UUID()
        bar.update([
            .init(id: a, title: "Terminal"),
            .init(id: b, title: "Terminal 2"),
            .init(id: c, title: "Explorateur", symbol: "folder"),
        ], selectedID: a)
        window.layoutIfNeeded()
        bar.layoutSubtreeIfNeeded()

        var closed: [UUID] = []
        var closedOthers: [(UUID, [UUID])] = []
        var closedRight: [(UUID, [UUID])] = []
        bar.onClose = { closed.append($0) }
        bar.onCloseOthers = { closedOthers.append(($0, $1)) }
        bar.onCloseToRight = { closedRight.append(($0, $1)) }

        // Middle-click on an inactive tab's button closes it.
        let second = bar.tabControls[1]
        let (downOut, upOut) = try middleClickEvents(in: second.selectButton, window: window, upInside: false)
        second.selectButton.otherMouseDown(with: downOut)
        second.selectButton.otherMouseUp(with: upOut)
        XCTAssertTrue(closed.isEmpty, "Releasing middle-click outside the tab cancels close")

        let (downIn, upIn) = try middleClickEvents(in: second.selectButton, window: window, upInside: true)
        second.selectButton.otherMouseDown(with: downIn)
        second.selectButton.otherMouseUp(with: upIn)
        XCTAssertEqual(closed, [b])

        // Context menu titles and enablement.
        let firstMenu = try XCTUnwrap(bar.tabControls[0].contextMenu())
        XCTAssertEqual(firstMenu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Fermer", "Fermer les autres", "Fermer les onglets à droite", "Ouvrir dans le Finder"])
        XCTAssertTrue(try XCTUnwrap(firstMenu.item(withTitle: "Fermer")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(firstMenu.item(withTitle: "Fermer les autres")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(firstMenu.item(withTitle: "Fermer les onglets à droite")).isEnabled)

        let lastMenu = try XCTUnwrap(bar.tabControls[2].contextMenu())
        XCTAssertTrue(try XCTUnwrap(lastMenu.item(withTitle: "Fermer")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(lastMenu.item(withTitle: "Fermer les autres")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(lastMenu.item(withTitle: "Fermer les onglets à droite")).isEnabled)

        let othersItem = try XCTUnwrap(firstMenu.item(withTitle: "Fermer les autres"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(othersItem.action), to: othersItem.target, from: othersItem))
        XCTAssertEqual(closedOthers.first?.0, a)
        XCTAssertEqual(closedOthers.first?.1, [b, c])

        let rightItem = try XCTUnwrap(firstMenu.item(withTitle: "Fermer les onglets à droite"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(rightItem.action), to: rightItem.target, from: rightItem))
        XCTAssertEqual(closedRight.first?.0, a)
        XCTAssertEqual(closedRight.first?.1, [b, c])
    }

    // MARK: - Closing Every Tab Type & Neighbor Selection

    func testClosingEveryTabTypeSelectsNeighboringTab() throws {
        let root = try makeTempDir()
        let project = WorkspaceProject(path: root.path)
        let session = SessionRecord(title: "Work")
        project.sessions = [session]
        var doc = WorkspaceDocument()
        doc.projects = [project]
        doc.selectedSessionID = session.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loaded = try XCTUnwrap(controller.document.projects.first?.sessions.first)
        let run = try XCTUnwrap(controller.runs[loaded.id])
        let t1 = run.selectedTabID
        _ = run.addTerminalTab()
        let t2 = run.selectedTabID
        controller.configureLayout(run.layout, in: run)

        let chatTab = controller.openChatable(in: run, directory: root.path, agent: .claude, mode: .direct)
        let ctoTab = controller.openChatable(in: run, directory: root.path, agent: .claude, mode: .cto)
        let browser = ChromiumTab(sessionID: loaded.id, ownerID: try XCTUnwrap(run.focusedPane?.id), url: "https://example.com")
        loaded.chromeTabs = [browser]
        controller.showFileExplorer()
        let explorerID = try XCTUnwrap(loaded.fileExplorer?.id)
        controller.showGitDiff()
        let diffID = try XCTUnwrap(loaded.gitDiff?.id)
        controller.render(focus: false)

        // Dock strip order: [t1, t2, chatTab, ctoTab, browser, explorerID, diffID]
        XCTAssertEqual(controller.dockLayout(for: run).root.groups.first?.tabs,
                       [t1, t2, chatTab.id, ctoTab.id, browser.id, explorerID, diffID])
        // Every tab in the bar exposes a close button.
        let bar = try XCTUnwrap(controller.detail.dock.tabBars.first)
        XCTAssertEqual(bar.tabControls.count, 7)
        XCTAssertTrue(bar.tabControls.allSatisfy(\.canClose))

        // Close rightmost tab (Git Diff) -> selects left neighbor (Explorer).
        controller.requestCloseTab(diffID)
        XCTAssertEqual(controller.activeTabID(in: run), explorerID)
        XCTAssertEqual(loaded.gitDiff?.isOpen, false)

        // Select browser -> close browser -> selects right neighbor (Explorer).
        XCTAssertTrue(controller.selectChromeTab(browser.id))
        XCTAssertEqual(controller.activeTabID(in: run), browser.id)
        controller.requestCloseTab(browser.id)
        XCTAssertEqual(controller.activeTabID(in: run), explorerID)
        XCTAssertTrue(loaded.chromeTabs?.isEmpty == true)

        // Close Explorer -> selects left neighbor (CTO).
        controller.requestCloseTab(explorerID)
        XCTAssertEqual(controller.activeTabID(in: run), ctoTab.id)
        XCTAssertEqual(loaded.fileExplorer?.isOpen, false)

        // Close idle CTO tab -> selects left neighbor (Chatable).
        controller.requestCloseTab(ctoTab.id)
        XCTAssertEqual(controller.activeTabID(in: run), chatTab.id)

        // Close idle Chatable tab -> selects left neighbor (t2).
        controller.requestCloseTab(chatTab.id)
        XCTAssertEqual(controller.activeTabID(in: run), t2)

        // Select t1 (leftmost of [t1, t2]) -> close t1 via Cmd+W -> selects right neighbor (t2).
        controller.selectTerminalTab(t1)
        XCTAssertEqual(controller.activeDockTabID, t1)
        controller.closeActiveTab(nil)
        XCTAssertEqual(controller.activeTabID(in: run), t2)
        XCTAssertEqual(run.terminalTabs.count, 1)
    }

    // MARK: - Confirmation Protection (Terminal Agent, Live Foreground Process, Chatable, CTO Workers, Sole Session Tab)

    func testConfirmationProtectsRunningAgentProcessChatableAndCTOWorker() throws {
        let root = try makeTempDir()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        let project = WorkspaceProject(path: root.path)
        let first = SessionRecord(title: "Première")
        let second = SessionRecord(title: "Agent actif")
        project.sessions = [first, second]
        var doc = WorkspaceDocument()
        doc.projects = [project]
        doc.selectedSessionID = second.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loadedSecond = try XCTUnwrap(controller.document.projects.first?.sessions.last)
        let run = try XCTUnwrap(controller.runs[loadedSecond.id])
        let firstTabID = run.selectedTabID
        let secondPane = run.addTerminalTab()
        let secondTabID = run.selectedTabID
        controller.configureLayout(run.layout, in: run)

        var prompts: [(title: String, message: String, confirm: () -> Void)] = []
        controller.confirmClosePrompt = { title, message, _, onConfirm in
            prompts.append((title, message, onConfirm))
        }

        // 1. Terminal tab with an active agent asks confirmation; cancelling keeps it open.
        secondPane.state = .running
        secondPane.program = TerminalProgramStatus(application: "claude-code", state: .working)
        controller.requestCloseTab(secondTabID)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(run.terminalTabs.count, 2, "Cancelling must not close the active agent tab")
        prompts.removeLast().confirm()
        XCTAssertEqual(run.terminalTabs.count, 1)
        XCTAssertEqual(controller.activeTabID(in: run), firstTabID)

        // 2. Chatable tab mid-turn asks confirmation; cancelling keeps turn running.
        let chatTab = controller.openChatable(in: run, directory: root.path, agent: .claude, mode: .direct)
        let chatView = try XCTUnwrap(controller.chatableViews[chatTab.id])
        let chatClient = TabCloseStubClient()
        chatView.agentClient = chatClient
        chatView.submit(prompt: "Analyse le dépôt")
        XCTAssertTrue(chatView.isRunning)
        controller.requestCloseTab(chatTab.id)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(chatView.isRunning)
        XCTAssertEqual(loadedSecond.chatableTabs?.count, 1)
        prompts.removeLast().confirm()
        XCTAssertTrue(chatClient.turns.first?.handle.cancelled == true)
        XCTAssertNil(loadedSecond.chatableTabs)

        // 3. CTO tab with a running worker asks confirmation even when CTO orchestrator itself is idle.
        let ctoTab = controller.openChatable(in: run, directory: root.path, agent: .claude, mode: .cto)
        let ctoView = try XCTUnwrap(controller.chatableViews[ctoTab.id])
        let ctoClient = TabCloseStubClient()
        ctoView.agentClient = ctoClient
        _ = try ctoView.ctoSpawnWorker(.init(name: "Worker", path: "app", prompt: "Travaille", agent: .claude))
        XCTAssertFalse(ctoView.isRunning)
        XCTAssertTrue(ctoView.hasActiveWork)
        controller.requestCloseTab(ctoTab.id)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].message.contains("CTO"))
        XCTAssertEqual(loadedSecond.chatableTabs?.count, 1)
        prompts.removeLast().confirm()
        XCTAssertTrue(ctoClient.turns.first?.handle.cancelled == true)
        XCTAssertNil(loadedSecond.chatableTabs)

        // 4. Closing the sole terminal tab of a session running an agent reuses the sidebar confirmation path
        //    and selects the neighboring session once confirmed.
        let solePane = try XCTUnwrap(run.focusedPane)
        solePane.state = .running
        solePane.program = TerminalProgramStatus(application: "codex", state: .working)
        controller.requestCloseTab(firstTabID)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].title.contains("Supprimer la session"))
        XCTAssertEqual(controller.document.projects.first?.sessions.count, 2)
        prompts.removeLast().confirm()
        XCTAssertEqual(controller.document.projects.first?.sessions.count, 1)
        XCTAssertEqual((controller.sidebar.selection as? SessionRecord)?.id, first.id)
    }

    func testClosingIdleSoleTerminalTabDeletesSessionDirectlyAndSelectsNeighbor() throws {
        let root = try makeTempDir()
        let project = WorkspaceProject(path: root.path)
        let first = SessionRecord(title: "Première")
        let second = SessionRecord(title: "Deuxième")
        project.sessions = [first, second]
        var doc = WorkspaceDocument()
        doc.projects = [project]
        doc.selectedSessionID = first.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loadedFirst = try XCTUnwrap(controller.document.projects.first?.sessions.first)
        let run = try XCTUnwrap(controller.runs[loadedFirst.id])
        // Stop shell so the pane is guaranteed idle with no foreground process.
        run.focusedPane?.terminal.stop()
        run.focusedPane?.state = .saved
        var confirmedCount = 0
        controller.confirmClosePrompt = { _, _, _, onConfirm in
            confirmedCount += 1
            onConfirm()
        }

        controller.requestCloseTab(run.selectedTabID)
        XCTAssertEqual(confirmedCount, 0, "An idle sole terminal tab closes without a modal confirmation")
        XCTAssertEqual(controller.document.projects.first?.sessions.map(\.id), [second.id])
        XCTAssertEqual((controller.sidebar.selection as? SessionRecord)?.id, second.id)
    }

    func testForegroundProcessInRealShellRequiresConfirmationBeforeClosingTab() throws {
        let root = try makeTempDir()
        let record = SessionRecord(title: "Shell")
        record.directory = root.path
        var doc = WorkspaceDocument()
        doc.sessions = [record]
        doc.selectedSessionID = record.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loaded = try XCTUnwrap(controller.document.sessions.first)
        let run = try XCTUnwrap(controller.runs[loaded.id])
        let secondPane = run.addTerminalTab()
        let secondTabID = run.selectedTabID
        controller.configureLayout(run.layout, in: run)
        controller.launch(secondPane, in: run)

        let started = expectation(description: "foreground process started")
        secondPane.terminal.onTitle = { if $0 == "busy-now" { started.fulfill() } }
        XCTAssertTrue(secondPane.terminal.sendInput("printf '\\033]0;busy-now\\007'; sleep 30\n"))
        wait(for: [started], timeout: 5)

        let deadline = Date().addingTimeInterval(3)
        while secondPane.terminal.isForegroundShell && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertFalse(secondPane.terminal.isForegroundShell, "sleep 30 must own the foreground process group")

        var prompted = false
        var confirmBlock: (() -> Void)?
        controller.confirmClosePrompt = { _, _, _, onConfirm in
            prompted = true
            confirmBlock = onConfirm
        }
        controller.requestCloseTab(secondTabID)
        XCTAssertTrue(prompted)
        XCTAssertEqual(run.terminalTabs.count, 2, "Running foreground command must not be interrupted without confirmation")

        confirmBlock?()
        XCTAssertEqual(run.terminalTabs.count, 1)
    }

    // MARK: - Split Views & Batch Close ("Fermer les autres", "Fermer les onglets à droite")

    func testSplitViewsBatchCloseAndEmptyGroupFallback() throws {
        let root = try makeTempDir()
        let record = SessionRecord(title: "Split")
        record.directory = root.path
        var doc = WorkspaceDocument()
        doc.sessions = [record]
        doc.selectedSessionID = record.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loaded = try XCTUnwrap(controller.document.sessions.first)
        let run = try XCTUnwrap(controller.runs[loaded.id])
        let t1 = run.selectedTabID
        let p2 = run.addTerminalTab()
        let t2 = run.selectedTabID
        p2.state = .saved
        _ = run.addTerminalTab()
        let t3 = run.selectedTabID
        run.focusedPane?.state = .saved
        let chat = controller.openChatable(in: run, directory: root.path, agent: .agy, mode: .direct)
        controller.showGitDiff()
        let diff = try XCTUnwrap(loaded.gitDiff?.id)

        // Split: Left group = [t1, t2, t3], Right group = [chat, diff]
        var layout = controller.dockLayout(for: run)
        let leftGroup = layout.activeGroup
        XCTAssertTrue(layout.move(chat.id, to: leftGroup, edge: .right))
        let rightGroup = layout.activeGroup
        XCTAssertTrue(layout.move(diff, to: rightGroup, edge: .center))
        loaded.dockLayout = layout
        controller.selectTerminalTab(t1)
        controller.render(focus: false)

        XCTAssertEqual(controller.detail.dock.tabBars.count, 2)

        // "Fermer les onglets à droite" from t1 in Left group closes t2 & t3 without touching Right group!
        controller.requestCloseTabs([t2, t3], keeping: t1)
        XCTAssertEqual(run.terminalTabs.map(\.id), [t1])
        XCTAssertEqual(loaded.chatableTabs?.map(\.id), [chat.id])
        XCTAssertEqual(loaded.gitDiff?.isOpen, true)

        // "Fermer les autres" from chat in Right group closes diff without touching Left group.
        controller.requestCloseTabs([diff], keeping: chat.id)
        XCTAssertEqual(loaded.gitDiff?.isOpen, false)
        XCTAssertEqual(loaded.chatableTabs?.map(\.id), [chat.id])
        XCTAssertEqual(run.terminalTabs.map(\.id), [t1])

        // Closing the sole tab (chat) of the Right split group collapses the split and selects Left group's tab (t1).
        XCTAssertTrue(controller.selectChatableTab(chat.id))
        controller.requestCloseTab(chat.id)
        XCTAssertEqual(controller.dockLayout(for: run).root.groups.count, 1)
        XCTAssertEqual(controller.activeTabID(in: run), t1)
    }

    func testBatchCloseGroupedConfirmationProtectsRunningTabs() throws {
        let root = try makeTempDir()
        let record = SessionRecord(title: "Batch")
        record.directory = root.path
        var doc = WorkspaceDocument()
        doc.sessions = [record]
        doc.selectedSessionID = record.id

        let (controller, window) = try makeController(document: doc, root: root)
        defer { controller.stopAll(); window.close() }

        let loaded = try XCTUnwrap(controller.document.sessions.first)
        let run = try XCTUnwrap(controller.runs[loaded.id])
        let t1 = run.selectedTabID
        let p2 = run.addTerminalTab()
        let t2 = run.selectedTabID
        p2.state = .running
        p2.program = TerminalProgramStatus(application: "codex", state: .working)
        let p3 = run.addTerminalTab()
        let t3 = run.selectedTabID
        p3.state = .saved

        var confirmCalls = 0
        var confirmBlock: (() -> Void)?
        controller.confirmClosePrompt = { _, _, _, onConfirm in
            confirmCalls += 1
            confirmBlock = onConfirm
        }

        controller.requestCloseTabs([t2, t3], keeping: t1)
        XCTAssertEqual(confirmCalls, 1, "Batch close must show a single grouped confirmation")
        XCTAssertEqual(run.terminalTabs.count, 3)

        confirmBlock?()
        XCTAssertEqual(run.terminalTabs.map(\.id), [t1])
        XCTAssertEqual(controller.activeTabID(in: run), t1)
    }

    func testCmdWShortcutConfigurationAndFileExplorerFallback() throws {
        let suite = "Mimpli.ShortcutCloseTab.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.shortcut(for: .closeTab), Shortcut("w"))
        XCTAssertEqual(settings.shortcut(for: .closeWindow), Shortcut("w", [.command, .shift]))

        // When FileExplorer has no open file buffer, Cmd+W must NOT be swallowed.
        _ = NSApplication.shared
        let root = try makeTempDir()
        let explorer = FileExplorerView(state: FileExplorerState(), session: UUID(), connection: nil)
        explorer.directories = { [root.path] }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = explorer
        defer { window.close() }
        explorer.focus()
        let cmdW = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "w",
            charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13
        ))
        XCTAssertFalse(explorer.performKeyEquivalent(with: cmdW),
                       "With no open file buffer, Cmd+W should propagate to close the Explorer tab")
    }

    // MARK: - Visual Snapshots (Light & Dark, Narrow & Numerous Tabs, CTO Agents in Sidebar)

    func testRenderNarrowAndNumerousTabsSnapshots() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["TERMISH_TAB_PREVIEW_DIR"] else {
            throw XCTSkip("Set TERMISH_TAB_PREVIEW_DIR to render tab & sidebar snapshots.")
        }
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            WorkspaceTheme.refresh()
        }

        for (name, mode) in [("clair", InterfaceAppearance.day), ("sombre", InterfaceAppearance.night)] {
            let suite = "Mimpli.TabSnap.\(UUID())"
            suites.append(suite)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let settings = TermiaSettings(defaults: defaults)
            settings.setInterfaceAppearance(mode)
            let appearanceController = InterfaceAppearanceController(settings: settings)
            defer { withExtendedLifetime(appearanceController) {} }

            // 1. Numerous tabs in a normal bar (with one inactive tab hovered).
            let manyBar = SessionTabBar()
            let manyItems: [SessionTabBar.Item] = [
                .init(id: UUID(), title: "Terminal"),
                .init(id: UUID(), title: "Claude · Auth", symbol: "bubble.left.and.bubble.right"),
                .init(id: UUID(), title: "CTO · Pilotage", symbol: "point.3.connected.trianglepath.dotted"),
                .init(id: UUID(), title: "localhost:3000", symbol: "globe"),
                .init(id: UUID(), title: "Explorateur", symbol: "folder"),
                .init(id: UUID(), title: "Git Diff", symbol: "plus.forwardslash.minus"),
                .init(id: UUID(), title: "Terminal 2"),
                .init(id: UUID(), title: "Terminal 3"),
            ]
            manyBar.update(manyItems, selectedID: manyItems[0].id)
            try writeSnapshot(manyBar, size: NSSize(width: 780, height: 36), to: outputDir, name: "onglets-nombreux-\(name).png") {
                manyBar.tabControls[2].setHovered(true)
            }

            // 2. Narrow bar with numerous tabs (overflowing cleanly, + button intact).
            let narrowBar = SessionTabBar()
            narrowBar.update(manyItems, selectedID: manyItems[1].id)
            try writeSnapshot(narrowBar, size: NSSize(width: 340, height: 36), to: outputDir, name: "onglets-etroits-\(name).png") {
                narrowBar.tabControls[0].setHovered(true)
            }

            // 3. Split dock view with narrow left & right strips.
            let dock = SessionDockView()
            let a = UUID(), b = UUID(), c = UUID(), d = UUID()
            var layout = SessionDockLayout(tabs: [a, b, c, d], selected: a)
            let first = layout.activeGroup
            _ = layout.move(c, to: first, edge: .right)
            let second = layout.activeGroup
            _ = layout.move(d, to: second, edge: .center)
            dock.update(
                session: UUID(),
                layout: layout,
                items: [
                    .init(id: a, title: "Terminal principal"),
                    .init(id: b, title: "Agent Codex", symbol: "bubble.left.and.bubble.right"),
                    .init(id: c, title: "CTO", symbol: "point.3.connected.trianglepath.dotted"),
                    .init(id: d, title: "Explorateur", symbol: "folder"),
                ],
                browserAvailable: true
            ) { _ in
                let pane = NSView()
                WorkspaceTheme.fill(pane, color: WorkspaceTheme.canvas)
                return pane
            }
            try writeSnapshot(dock, size: NSSize(width: 520, height: 180), to: outputDir, name: "onglets-divises-\(name).png") {
                dock.tabBars.first?.tabControls.last?.setHovered(true)
            }

            // 4. Sidebar Agents panel (narrow 210pt) with regular agents + CTO workers (running, error, paused).
            let panel = SidebarAgentsPanel()
            let ctoID = UUID()
            let now = Date()
            panel.update([
                SidebarAgentItem(id: UUID(), sessionID: ctoID, agent: .claude, title: "Fermeture onglets",
                                 subtitle: "cto/onglets", machineName: nil, connectionID: nil,
                                 state: .working, stateChangedAt: now, isSelected: false,
                                 projectName: "Termiable", ctoTabID: ctoID),
                SidebarAgentItem(id: UUID(), sessionID: ctoID, agent: .codex, title: "Migration SQL",
                                 subtitle: nil, machineName: "radis", connectionID: nil,
                                 state: .error, stateChangedAt: now.addingTimeInterval(-10), isSelected: false,
                                 projectName: "formable", ctoTabID: ctoID),
                SidebarAgentItem(id: UUID(), sessionID: ctoID, agent: .agy, title: "Audit CSS",
                                 subtitle: nil, machineName: nil, connectionID: nil,
                                 state: .paused, stateChangedAt: now.addingTimeInterval(-20), isSelected: false,
                                 projectName: "marcelina", ctoTabID: ctoID),
                SidebarAgentItem(id: UUID(), sessionID: UUID(), agent: .claude, title: "Revue VT",
                                 subtitle: nil, machineName: nil, connectionID: nil,
                                 state: .blocked, stateChangedAt: now.addingTimeInterval(-5), isSelected: true),
                SidebarAgentItem(id: UUID(), sessionID: ctoID, agent: .claude, title: "CTO",
                                 subtitle: "Chatable", machineName: nil, connectionID: nil,
                                 state: .idle, stateChangedAt: now.addingTimeInterval(-60), isSelected: false),
            ])
            let host = NSView()
            WorkspaceTheme.fill(host, color: WorkspaceTheme.sidebar)
            panel.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(panel)
            NSLayoutConstraint.activate([
                panel.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                panel.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                panel.topAnchor.constraint(equalTo: host.topAnchor),
                panel.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
            try writeSnapshot(host, size: NSSize(width: 210, height: 200), to: outputDir, name: "agents-cto-\(name).png")
        }
    }

    private func writeSnapshot(
        _ view: NSView,
        size: NSSize,
        to directory: String,
        name: String,
        afterLayout: (() -> Void)? = nil
    ) throws {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setContentSize(size)
        window.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        afterLayout?()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        window.contentView = nil
        window.close()
    }
}

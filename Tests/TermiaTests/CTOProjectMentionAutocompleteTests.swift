import AppKit
import AgentsCore
import RemoteSSH
import XCTest
@testable import ChatableModule

private final class StubCTOAgentClient: ChatableAgentRunning {
    final class Handle: ChatableTurnHandle {
        func cancel() {}
    }

    var submittedPrompts: [String] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        submittedPrompts.append(request.prompt)
        onComplete(.success(ChatableTurnResult(conversationID: "cto-test", responseText: "OK")))
        return Handle()
    }
}

final class CTOProjectMentionAutocompleteTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-mentions-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeCTOView(
        targets: [CTOScopeTarget],
        connections: [SSHConnection] = []
    ) -> (ChatableView, StubCTOAgentClient) {
        let client = StubCTOAgentClient()
        let state = ChatableTabState(
            directory: tempDir.path,
            agent: .claude,
            mode: .cto,
            ctoTargets: targets,
            ctoProjectsOnly: true
        )
        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("cto.json"))
        let view = ChatableView(state: state, connection: nil, transcriptStore: store, agentClient: client)
        view.availableConnectionsProvider = { connections }
        return (view, client)
    }

    private func keyEvent(keyCode: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    @MainActor
    func testCTOProjectAutocompleteFiltersNavigatesAndInsertsWithReturnTabAndClick() throws {
        let radis = SSHConnection(name: "radis", host: "radis.local", user: "radis")
        let agentia = SSHConnection(name: "agentia", host: "agentia.local", user: "agentia")
        let targets = [
            CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia"),
            CTOScopeTarget(label: "radis:formable", directory: "/Users/radis/Projets/formable", connectionID: radis.id, connectionName: radis.name),
            CTOScopeTarget(label: "agentia:lumiable", directory: "/home/agentia/Projects/lumiable", connectionID: agentia.id, connectionName: agentia.name),
        ]
        let (view, _) = makeCTOView(targets: targets, connections: [radis, agentia])

        // 1. Typing '@' at start of input opens menu with all enabled CTO projects
        view.inputView.string = "@"
        view.inputView.setSelectedRange(NSRange(location: 1, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.items.map(\.title), ["termia", "formable", "lumiable"])
        XCTAssertEqual(view.inlineMenu.items.map(\.subtitle), [nil, "radis", "agentia"])
        XCTAssertEqual(view.inlineMenu.highlightedIndex, 0)

        // 2. Arrow Down / Up navigation
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 125))) // Down -> formable
        XCTAssertEqual(view.inlineMenu.highlightedIndex, 1)
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 125))) // Down -> lumiable
        XCTAssertEqual(view.inlineMenu.highlightedIndex, 2)
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 126))) // Up -> formable
        XCTAssertEqual(view.inlineMenu.highlightedIndex, 1)

        // 3. Return inserts '@formable ' and closes menu
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 36)))
        XCTAssertEqual(view.inputView.string, "@formable ")
        XCTAssertEqual(view.inputView.selectedRange().location, 10)
        XCTAssertTrue(view.inlineMenu.isHidden)

        // 4. Live filtering after punctuation + Tab insertion
        view.inputView.string = "Compare (@lum"
        view.inputView.setSelectedRange(NSRange(location: 13, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.items.map(\.title), ["lumiable"])
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 48))) // Tab
        XCTAssertEqual(view.inputView.string, "Compare (@lumiable ")
        XCTAssertTrue(view.inlineMenu.isHidden)

        // 5. Mid-sentence replacement via mouse click callback
        view.inputView.string = "Vérifie @ter puis lance les tests"
        view.inputView.setSelectedRange(NSRange(location: 12, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        let firstItem = try XCTUnwrap(view.inlineMenu.highlightedItem)
        view.inlineMenu.onSelect?(firstItem)
        XCTAssertEqual(view.inputView.string, "Vérifie @termia  puis lance les tests")
        XCTAssertEqual(view.inputView.selectedRange().location, 16)
        XCTAssertTrue(view.inlineMenu.isHidden)
    }

    @MainActor
    func testEscapeDismissesWithoutInsertingAndDoesNotBreakSlashOrNormalReturn() throws {
        let targets = [
            CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia"),
            CTOScopeTarget(label: "brefgo", directory: "/Users/jeremy/Projets/brefgo"),
        ]
        let (view, client) = makeCTOView(targets: targets)

        // 1. Open menu, then press Escape -> closes without modifying text
        view.inputView.string = "Analyse @ter"
        view.inputView.setSelectedRange(NSRange(location: 12, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)

        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 53))) // Escape
        XCTAssertTrue(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inputView.string, "Analyse @ter")

        // 2. Pressing Return while menu is closed does not get swallowed by autocomplete and submits normally
        XCTAssertFalse(view.handleInputSpecialKey(try keyEvent(keyCode: 36)))
        view.inputView.onSubmit?()
        XCTAssertEqual(client.submittedPrompts.count, 1)
        XCTAssertTrue(client.submittedPrompts[0].contains("Analyse @ter"))
        XCTAssertEqual(view.inputView.string, "")

        // 3. Slash commands still work cleanly in CTO mode
        view.inputView.string = "/pl"
        view.inputView.setSelectedRange(NSRange(location: 3, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.items.first?.title, "/plan")
        XCTAssertTrue(view.handleInputSpecialKey(try keyEvent(keyCode: 48))) // Tab
        XCTAssertEqual(view.inputView.string, "/plan ")
        XCTAssertTrue(view.inlineMenu.isHidden)
    }

    @MainActor
    func testUpdatingCTOTargetsRefreshesOpenMentionMenu() {
        let termia = CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia")
        let brefgo = CTOScopeTarget(label: "brefgo", directory: "/Users/jeremy/Projets/brefgo")
        let (view, _) = makeCTOView(targets: [termia])

        view.inputView.string = "@"
        view.inputView.setSelectedRange(NSRange(location: 1, length: 0))
        view.refreshAutocomplete()
        XCTAssertEqual(view.inlineMenu.items.map(\.title), ["termia"])

        view.toggleCTOTarget(brefgo)
        XCTAssertEqual(view.inlineMenu.items.map(\.title), ["termia", "brefgo"])
    }

    @MainActor
    func testRefreshAppearanceAfterDismissDoesNotCrash() {
        let radis = SSHConnection(name: "radis", host: "radis.local", user: "radis")
        let targets = [
            CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia"),
            CTOScopeTarget(label: "radis:formable", directory: "/Users/radis/Projets/formable", connectionID: radis.id, connectionName: radis.name),
        ]
        let (view, _) = makeCTOView(targets: targets, connections: [radis])

        view.inputView.string = "@"
        view.inputView.setSelectedRange(NSRange(location: 1, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.items.count, 2)

        view.inlineMenu.dismiss()
        XCTAssertTrue(view.inlineMenu.isHidden)
        XCTAssertTrue(view.inlineMenu.items.isEmpty)

        // Previously trapped with Index out of range when system appearance or worker machine colors refreshed after dismiss().
        view.inlineMenu.refreshAppearance()
        view.refreshWorkerMachineColors()
    }

    /// Generates Day & Night PNG screenshots of the CTO composer with the `@` project mention menu open
    /// when `CTO_SNAPSHOT_DIR` is set.
    @MainActor
    func testRenderProjectMentionAutocompleteSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else {
            throw XCTSkip("CTO_SNAPSHOT_DIR absent.")
        }
        let radis = SSHConnection(name: "radis", host: "radis.local", user: "radis")
        let agentia = SSHConnection(name: "agentia", host: "agentia.local", user: "agentia")
        let ovh3 = SSHConnection(name: "ovh3", host: "ovh3.local", user: "ubuntu")
        let targets = [
            CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia"),
            CTOScopeTarget(label: "radis:formable", directory: "/Users/radis/Projets/formable", connectionID: radis.id, connectionName: radis.name),
            CTOScopeTarget(label: "radis:marcelina", directory: "/Users/radis/Projets/marcelina", connectionID: radis.id, connectionName: radis.name),
            CTOScopeTarget(label: "agentia:lumiable", directory: "/home/agentia/Projects/lumiable", connectionID: agentia.id, connectionName: agentia.name),
            CTOScopeTarget(label: "ovh3:mia-recommander", directory: "/home/ubuntu/projets/mia", connectionID: ovh3.id, connectionName: ovh3.name),
        ]

        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            let (view, _) = makeCTOView(targets: targets, connections: [radis, agentia, ovh3])
            let size = NSSize(width: 820, height: 480)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = view
            window.setContentSize(size)
            view.layoutSubtreeIfNeeded()

            view.inputView.string = "Vérifie les tests sur @"
            view.inputView.setSelectedRange(NSRange(location: (view.inputView.string as NSString).length, length: 0))
            view.refreshAutocomplete()
            view.inlineMenu.moveSelection(by: 1) // highlight a remote project ("formable · radis") to verify machine tint
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))

            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let outURL = URL(fileURLWithPath: directory).appendingPathComponent("cto-mentions-\(name).png")
            try rep.representation(using: .png, properties: [:])?.write(to: outURL)
            window.contentView = nil
        }
    }
}
